# ACP client

A session on an [agent profile](models.md#agent-profiles) runs its turns through
an external coding agent that speaks the Agent Client Protocol over its stdio,
such as `agy acp`. The daemon stays the owner of the session: its transcript,
python kernel, inbox and settings. The agent owns its own loop, its model calls
and its conversation. This page covers the daemon side, which lives in
[`albedo/agent/acp_client`](../apps/albedo/src/albedo/agent/acp_client) and
[`session_agent`](../apps/albedo/src/albedo/session/routing/session_agent.gleam).
The [ACP adapter](acp.md) is the opposite direction, an editor driving Albedo.

In this code an "agent" is the external program. An "ACP session" elsewhere in
the daemon means an editor-attached session.

## Modules

| Module                                                                                                | Owns                                                                                    |
| ----------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------- |
| [`jsonrpc`](../apps/albedo/src/albedo/agent/acp_client/jsonrpc.gleam)                                 | JSON-RPC 2.0 frames                                                                     |
| [`wire`](../apps/albedo/src/albedo/agent/acp_client/wire.gleam)                                       | ACP params and typed readings of what an agent answers and reports                      |
| [`connection`](../apps/albedo/src/albedo/agent/acp_client/connection.gleam)                           | One agent process and the JSON-RPC conversation over its stdio                          |
| [`keeper`](../apps/albedo/src/albedo/agent/acp_client/keeper.gleam)                                   | One session's agent across turns: its process, its conversation and its settings        |
| [`options`](../apps/albedo/src/albedo/agent/acp_client/options.gleam)                                 | Which `session/set_config_option` requests a conversation needs                         |
| [`offers`](../apps/albedo/src/albedo/agent/acp_client/offers.gleam)                                   | The models and thought levels an agent reported, kept by profile                        |
| [`enquiry`](../apps/albedo/src/albedo/agent/acp_client/enquiry.gleam)                                 | Asking an agent what it offers without a turn, and the enquiries a setup form follows   |
| [`sign_in`](../apps/albedo/src/albedo/agent/acp_client/sign_in.gleam)                                 | Whether an agent is asked to sign a person in, and what to run by hand                  |
| [`agent_file`](../apps/albedo/src/albedo/agent/acp_client/agent_file.gleam)                           | The agent definition Antigravity is launched with, and its manifest entry               |
| [`prompt`](../apps/albedo/src/albedo/agent/acp_client/prompt.gleam)                                   | A turn's prompt blocks, and the earlier conversation as text                            |
| [`driver`](../apps/albedo/src/albedo/agent/acp_client/driver.gleam)                                   | One turn: stored rows, live output, python calls, steering, permission answers, stop    |
| [`ask`](../apps/albedo/src/albedo/agent/acp_client/ask.gleam)                                         | One prompt whose answer is only its text, for a summary                                 |
| [`backoff`](../apps/albedo/src/albedo/agent/context/backoff.gleam)                                    | When a fold that failed is tried again                                                  |
| [`bridge`](../apps/albedo/src/albedo/agent/acp_client/bridge.gleam)                                   | Conversation token to the turn that serves its python calls, and the listener's address |
| [`mcp_server`](../apps/albedo/src/albedo/agent/acp_client/mcp_server.gleam)                           | The MCP server with one tool, `python`                                                  |
| [`http_agent_mcp`](../apps/albedo/src/albedo/http/connections/http_agent_mcp.gleam)                   | The loopback route `POST /mcp/<token>`                                                  |
| [`session_agent`](../apps/albedo/src/albedo/session/routing/session_agent.gleam)                      | The session's keeper, and the turn or compaction as its worker runs it                  |
| [`agent_handoff`](../apps/albedo/src/albedo/session/routing/agent_handoff.gleam)                      | The session's history as its compaction strategy prepares it for the agent              |
| [`agent_conversations`](../apps/albedo/src/albedo/records/storage/sessions/agent_conversations.gleam) | The table that keeps a session's conversation, how far it read and how full it is       |

## Where a turn forks

`session_turn.prepare_turn_pipeline` asks
[`session_provider.configured_agent`](../apps/albedo/src/albedo/session/history/session_provider.gleam)
before it commits a turn's inputs. An error, such as a program that is not
found, refuses the turn with its inputs still waiting, as a missing provider
does. `Ok(Some(choice))` becomes `session_run.Agent(choice)`, and `Ok(None)`
becomes `session_run.ModelLoop`.

[`session_run.start`](../apps/albedo/src/albedo/session/work/session_run.gleam)
builds the worker's closures as for any turn. For `Agent` and `turn.Turn` work
its worker runs `session_agent.run` instead of `loop.run`, with a
`tool_step.ToolStep` made from the same closures (commit, publish, tool
progress, kernel acquire), the same steering drain and the loop's own `refresh`,
hook and quiet callbacks. For `Agent` and `turn.Compaction` work it runs
`session_agent.compact`, and for `Agent` and `turn.Summary` work
`session_agent.summarize`. See [compaction](#compaction) and
[branch summaries](#branch-summaries). Other work does not reach the agent:

- A background call is refused in `session_turn.start_background`. A background
  call repeats a request a model was sent, and an agent's turns send none of
  Albedo's. The [warmer](../extensions/warm/README.md) therefore never warms
  such a session.
- A title or a side question goes to the profile's fallback. See
  [requests outside a turn](#requests-outside-a-turn).

## The agent's process

The session actor holds one
[`keeper.Keeper`](../apps/albedo/src/albedo/agent/acp_client/keeper.gleam) in
`State.agent`. `session_agent.keeper` starts it at the session's first agent
turn, with the actor as its owner. The keeper is a process of its own, so the
actor never waits on the agent, and a turn's worker can be killed by Stop
without taking the agent with it. A keeper that died is replaced at the next
turn (`keeper.living`), since its agent went with it.

Each turn's worker calls `keeper.open(keeper, spec)`. The keeper then:

1. Replaces the running agent when `spec.launch` differs from the launch it was
   started with. The launch is the executable, its arguments, its environment
   and the session's working folder.
2. Waits for a running agent to answer every request earlier turns sent it. See
   [reports of an earlier prompt](#reports-of-an-earlier-prompt).
3. Starts the agent when none runs, sends `initialize`, and refuses an agent
   that takes no MCP server over HTTP.
4. Uses the conversation already open when it belongs to `spec.profile`.
   Otherwise it reads the session's saved conversation and, when the profile
   matches and the agent advertises `sessionCapabilities.resume`, sends
   `session/resume` with the MCP address again. An agent that refuses the resume
   gets a new conversation instead.
5. Opens a new conversation with `session/new` otherwise, at the MCP address the
   process was first given. `agy` keeps a server's name for the first address it
   came with and gives a second address a name of its own, such as
   `albedo_f83fbe07`, which the instructions do not name, so a conversation that
   replaced a folded one could not call python. An agent that refuses to resume
   or open a conversation until someone has signed in is
   [asked to sign the person in](#signing-in), and is sent the request once
   more.
6. Hands the options the agent reported for the conversation to `spec.offered`,
   which records [what the agent offers](models.md#what-the-agent-reported) for
   the profile. This comes before any setting is sent, so a turn whose model the
   agent refuses still learns the list.
7. Sends `session/set_config_option` for each setting that differs
   (`options.changes`), one at a time, reading the options the agent reports
   back and handing each report to `spec.offered` too.

The keeper ends its agent when the session actor exits (unload, close, deletion
or daemon drain), when `keeper.close` is called, and when a later launch
differs. It notices an agent that died by its monitor and starts another at the
next turn. A failed `open` ends the agent it was talking to, so the next turn
starts a clean one.

`open` waits on the keeper, on the keeper's exit and on the turn's stop latch. A
turn stopped while the agent is being readied ends as cancelled, and the keeper
finishes what it began for the next turn.

While the keeper readies the agent it refuses the agent's requests and drops its
notifications. After a turn the agent's events still go to that turn's worker,
which is gone, so they are dropped until the next `open` takes them back. A
request the agent makes between turns is therefore not answered.

### Signing in

An agent signs in by itself and keeps its own credential. One that is not signed
in refuses `session/new` and `session/resume` with the protocol's
`auth_required` error (`-32000`, `wire.auth_required`). `keeper.admitted` then
follows `Spec.sign_in`
([`sign_in.SignIn`](../apps/albedo/src/albedo/agent/acp_client/sign_in.gleam)):

- `ThroughAgent` sends `authenticate` with the first id of the `authMethods` the
  agent advertised in its greeting, and tells `waiting` that it did. `agy` then
  opens its sign-in in a browser on the daemon's machine and answers once the
  person finished. The keeper waits `patience_ms` for that, five minutes
  (`sign_in.patience_ms`) for a turn and for a setup form. It then sends the
  refused request again, once.
- `ByHand` sends nothing, so nothing opens a browser. A model picker's read of
  the agent's models uses it.

Every failure ends with `advice`, what to run by hand: for an `antigravity`
profile `agy login`, or `agy login --no-browser` on a machine with no browser,
and for any other agent its own sign-in command (`sign_in.advice`). That covers
an agent that advertises no way to sign in, a sign-in the agent refused, one
nobody finished in time, and an agent that still refuses after a sign-in.

A turn says it is waiting with a note in the session (`sign_in.waiting`), which
names the browser and the command. The wait is the only one in the keeper that a
person ends:

- A worker whose turn is stopped tells the keeper so (the keeper's `asked` sends
  the worker's pid on its `stops` subject), and the keeper watches for the
  worker's exit as well, since a killed worker says nothing.
- An enquiry that is given up kills the process that owns its keeper.

Either ends the agent's program, because the keeper has no other way to end an
`authenticate` it sent, and the sign-in page `agy` serves goes with the program.
The next turn starts a new agent. A sign-in that timed out ends the agent the
same way.

### Reports of an earlier prompt

A prompt can outlive its turn: `end_turn()`, Stop and leaving the agent cancel
it and wait two seconds for its answer, and a worker that was killed sent no
cancel at all. A `session/update` names its conversation and not its prompt, so
a report that arrives late would read as the next turn's own text.

An agent sends every report of a prompt before it answers the prompt, and the
connection passes events on in the order they arrive. So `keeper.open` asks the
connection to say when no request waits for its answer (`connection.quiet`), and
takes the agent's events itself meanwhile, which drops them. An agent that is
not quiet after 250 ms is sent `session/cancel` for the session's conversation
and given ten seconds. One that still has not answered is ended, and the turn
starts another agent that resumes the conversation: a new process cannot report
on the old one's prompt.

## Shared agents

The [proxy host](../extensions/proxy/README.md#share-an-acp-agent) runs the
agent. The [client](../extensions/albedo_proxy/README.md#remote-agents) owns the
session, checkout, transcript, kernel and keeper. Its
[connection](../apps/albedo/src/albedo/agent/acp_client/connection.gleam) starts
the [WebSocket helper](../python/runtime/services/albedo_acp_proxy.py) the
Albedo provider names, with the profile's
[outbound route](network.md#configure-routes) in its setup. It reads the key
from stdin and sends it only in the upgrade request.

The first frame gives `profile`, `flavor` and `instructions`. The proxy's
[relay](../extensions/proxy/src/albedo_ext_proxy/relay.gleam) checks that the
host shares that local `acp` profile and that the flavor matches. The daemon's
[local agents](../apps/albedo/src/albedo/agent/acp_client/local_agents.gleam)
install the definition and launch the saved command with its own environment in
`$ALBEDO_HOME/acp/proxy`. The relay checks the profile again before each prompt.

Each subsequent text frame carries one JSON-RPC message or MCP request or reply,
up to 64 MiB. The helper strips `cwd` and replaces the local MCP URL with
`[true]` in `mcpServers`. The relay's
[decoder](../extensions/proxy/src/albedo_ext_proxy/relay_wire.gleam) passes what
the editor may ask to the daemon, which supplies its own workspace and loopback
MCP URL. `[]` requests no tools. Each call travels back as
`{"mcp":1,"body":"..."}`. The helper posts the body to the client's local MCP
server and returns the answer with the same id. Only the active turn serves
Python calls. Updates and cancellation can pass while a call waits.

The daemon sets the profile's saved mode when the agent offers that option. The
client can set the model and thought level, not the mode. It cannot sign in or
resume a conversation by id. Whatever the host refuses, it states in one
`{"relay_error":"..."}` frame before it closes the socket, and the helper writes
its own failures the same way, so the client's turn ends with the cause. Closing
the socket stops the agent and retires its MCP address. After a disconnect, the
keeper starts a new conversation from the local transcript.

## Conversation storage

Table `agent_conversations` maps a session to `(profile, conversation, token)`:
[`agent_conversations.gleam`](../apps/albedo/src/albedo/records/storage/sessions/agent_conversations.gleam).
`conversation.initialise` creates it, which is an
[additive](migrations.md#downgrades) change. Deleting a session deletes its row,
and [transfers](../apps/albedo/src/albedo/records/transfer/transfer.gleam)
exclude the table, because the agent keeps the conversation on the machine it
ran on.

A new conversation is saved only once the agent has taken a turn's first prompt:
the driver calls `keeper.told` at the agent's first report on the conversation
or its first answer. Until then the conversation holds none of the session's
history, so a turn that failed, was stopped, or had its prompt refused finds it
new again and sends the history again.

The row also keeps `through`, the newest transcript row the agent wrote or was
sent, and `used` and `size`, the tokens the agent last reported the conversation
to hold and the window they fill (`usage_update`). A turn's worker tells the
keeper both as the turn ends (`keeper.reported`, `keeper.caught_up`), and the
keeper saves them with the row. `upgrade_agent_conversations.sql` adds the three
columns to a table created before them.

`session_configure` calls `session_agent.release` when a session's profile
changes. It ends the agent and deletes the row, because turns another profile
runs are not in the agent's conversation. Coming back to the agent opens a new
conversation from the transcript. Changing only the model or effort keeps the
conversation and sets the option at the next turn.

A profile rename does not rename the saved row's profile, so the next turn opens
a new conversation.

A [rewind](sessions.md) deletes the row in the transaction that removes the rows
(`history.remove_tail`): the agent's conversation still holds them. The next
turn opens a new conversation from what is left. A fork copies no row, so the
branch opens its own.

## Settings

[`options.wanted`](../apps/albedo/src/albedo/agent/acp_client/options.gleam)
holds a conversation to three options:

| Option          | Value                                      | When it differs                                                     |
| --------------- | ------------------------------------------ | ------------------------------------------------------------------- |
| `model`         | The session's model                        | Always sent. An agent that refuses it fails the turn with its words |
| `thought_level` | `types.effort_name` of the resolved effort | Sent only when the agent lists the value among the option's choices |
| `mode`          | The profile's `agent.mode`                 | Always sent                                                         |

An option the agent does not report is left alone. A session whose effort
resolves to none keeps the agent's own level.

Agents agree on the ids `model` and `mode`, and not on the thought level, so
`options.named` finds it: the option with the id `thought_level` (`agy`), else
one in the category `thought_level` (`omp` calls it `thinking`), else one with
the id `thinking`. It is set under the agent's id. The effort `none` is the
agent's `off` (`options.level`), and
[what the agent offers](models.md#what-the-agent-reported) keeps each model's
levels under the names efforts have (`options.levels`), so the picker lists
`none`, `low`, `high` and `max` for an `omp` model that offers `off`, `auto`,
`low`, `high` and `max`. A model no conversation was on yet is offered the
levels the agent listed for the others.

The keeper compares the session's settings with what the agent last reported:
when the conversation opened, after each setting, and in the
`config_option_update` reports of a turn (`keeper.noticed`), so a model the
agent changed by itself is set back at the next turn. A setting a turn asked for
without reading the answer is in doubt (`keeper.doubt`) and is sent again at the
next turn whatever the session wants then.

## System prompt

`session_agent.launch` decides how the agent reads Albedo's instructions
(`runtime.instructions`, which include the python binding documentation) and the
session's context blocks (`runtime.context`).

For `flavor: "antigravity"`:

1. [`agent_file.definition`](../apps/albedo/src/albedo/agent/acp_client/agent_file.gleam)
   builds an agent definition whose body is the instructions and a paragraph
   that says how to call the python tool. Its frontmatter sets
   `excludeDefaultComponents: true`, `mainAgent: true` and `subagent: false`,
   and has no `tools` key. Antigravity then drops its own system prompt and
   keeps only `call_mcp_tool`, `list_resources`, `read_resource` and
   `manage_task`. Naming tools in the definition makes `agy` fail to start the
   turn.
2. The definition's name is `albedo-` and 16 hex digits of a SHA-256 of its
   content, so sessions with the same instructions share one file.
3. `agent_file.install` writes `<home>/acp/agents/<name>/agent.md` when it is
   missing, and adds `{"path": "<home>/acp/agents"}` to the `entries` of
   `~/.gemini/config/agents.json` when it is not listed. It keeps every other
   entry and field, and refuses to rewrite a manifest it cannot read as that
   object.
4. The agent is launched with `--agent <name>` after the profile's arguments.
   New instructions change the name, so the keeper starts a new agent process
   and resumes the conversation in it.
5. The context blocks go in `_meta.antigravity.systemPrompt.append` of
   `session/new` and `session/resume`.

Each distinct set of instructions is one directory under `<home>/acp/agents`.
Every turn marks the definition it launches with as used, by its file's
modification time, and then removes the generated definitions no turn was
launched with for a week (`agent_file.sweep`). The rule needs no record of which
conversation or running agent uses which definition: a turn writes its
definition again when it is missing, before the agent is started or reused, so a
saved conversation whose definition was removed only costs its next turn a file.
Directories whose names do not start with `albedo-` are left alone.

For `flavor: "omp"` the instructions, the tool paragraph and the context blocks
are one text, written to `<home>/acp/omp/<name>.md` (`agent_file.system_prompt`,
`agent_file.keep`), and the agent is launched with
`--no-tools --system-prompt <file>` after the profile's arguments. `omp` then
reads the file as its whole system prompt and loads none of its own tools,
skills or rules, and the MCP server of its conversation stays, so its model has
`mcp__albedo_python` alone. Without `--no-tools`, `omp` reaches an MCP tool
through a shell command of the same name, which its model gets wrong.

Files under `<home>/acp/omp` are marked as used and swept after a week like the
definitions above (`agent_file.sweep_files`).

For any other agent the instructions, the tool paragraph and the context blocks
are one text. An agent that advertises `_meta.antigravity.systemPrompt.append`
takes it there. Any other is sent it in an `<instructions>` block ahead of the
first prompt of a new conversation.

Context blocks are read when a conversation opens. Memory or workspace notes
that change later reach the agent only in a new conversation.

## Prompt

A turn's prompt is the input that opened it
([`prompt.blocks`](../apps/albedo/src/albedo/agent/acp_client/prompt.gleam)):
text blocks, image blocks for pictures when the agent advertises
`promptCapabilities.image`, audio blocks for audio when it advertises
`promptCapabilities.audio`, and an embedded resource for video when it
advertises `promptCapabilities.embeddedContext`, since the protocol has no video
block. An attachment whose payload cannot be read, or of a kind the agent does
not take, is named in a text block instead. A payload the session stored is read
when its block is built (`prompt.payload`): `types.base64_string` gives a part
that only an HTTP request body can write, and an agent's message is one line.
Context a `Prompted` hook gives is sent after the turn's own blocks.

### Long prompts

`agy` cuts the text of one prompt at 192,000 bytes, counted over all its text
blocks together, and drops the rest behind a `<truncated N bytes>` mark. The
rest is the end: the newest history and the turn's own message. A text file sent
as an embedded resource counts as text when it is given as `text`, and does not
reach the model at all when it is given as `blob`.

So a prompt for an `antigravity` agent holds at most
`prompt.antigravity_text_bytes` (120,000) of text. `prompt.parts` cuts longer
blocks into several prompts, between lines where it can, and every part but the
last ends by saying that it continues. The driver and `ask.ask` send them in
order. An agent answers the prompt it holds, with `end_turn` and no usage, as
soon as it takes a later one, so each part after the first waits for the answer
to the one before it, and the agent's model reads them all in one request as
consecutive messages. Sent without that wait, three parts reached the model out
of order. This holds for a turn's opening prompt, a message that steers it, the
history a new conversation is handed and a summary's rows. A `GenericAgent` gets
one prompt whatever its length: nothing is known of its limit or of how it takes
a second prompt. `omp` took a prompt of 300,000 bytes whole.

### A second prompt while one is open

Words that join a turn after a tool result go to the agent as another prompt
(`driver.asked`). What an agent does with it differs:

| Agent      | The open prompt                                     | The new prompt                          |
| ---------- | --------------------------------------------------- | --------------------------------------- |
| `agy`      | answers `end_turn` at once, with no usage           | steers the work and answers it          |
| `omp`      | answers `cancelled`, and a tool call in flight ends | is answered with what the turn holds    |
| `vibe-acp` | goes on                                             | is refused: "A turn is already running" |

The driver sends such a prompt as it answers a tool call, so the two can cross:
an `omp` that reads the prompt first ends the call before its result arrives. A
prompt an agent refuses while an earlier one is still open is no failure of the
turn: the earlier prompt stays the turn's (`State.held_back`), and the refused
blocks go as the next prompt once it is answered.

`omp` has a method of its own that joins a running turn, `_session/steering`,
and says so in its greeting (`_meta.steering.supported`). The driver calls it
instead of a second prompt while one is open (`driver.joined`): the words are
read with the next tool result, nothing is cancelled, and the open prompt's
answer ends the turn. When `omp` answers that no turn is running the words go as
a prompt.

A python result's pictures ride in the MCP result. Its audio and video do not:
`agy` keeps a clip of an MCP result in a file and shows its model only the path,
and it drops MCP audio content. The driver sends them as a prompt
(`prompt.apart`, `prompt.attached`) before it answers the call, so the prompt
steers the agent and its model reads the result and the clips together. `agy`
answers the prompt it was working on once it has taken the new one, which takes
it several seconds for a video, so the driver holds the result until then, for
at most 45 seconds. A stop during that wait still ends the turn.

`omp` shows its model none of an MCP result's pictures, though it reports them
in the call's `rawOutput`: its model named a colour the picture did not have. So
the `omp` flavor's pictures go ahead of the result too
(`AgentTurn.result_pictures`), through `_session/steering`, and the result
carries none.

The clip types a session may hold come from the profile's route
(`Upstream.images.media`), narrowed to what the agent's prompt capabilities
carry (`prompt.readable`). The `acp` extension names Gemini's clip types for a
`gemini-` model on a profile whose `flavor` is `antigravity`, and none for any
other model or agent. A cell that shows a clip elsewhere is told the model does
not read it.

When the conversation is new and the session already has turns,
`session_agent.earlier` puts them ahead of the prompt:

1. It reads the transcript through the turn's opening commit and drops the
   turn's own opening rows.
2. It renders the rows as a request carries them
   ([`result_view.request_entries`](../apps/albedo/src/albedo/kernel/execution/result_view.gleam)),
   with timestamps and python results in their request form.
3. It projects them through the session's compaction strategy without compacting
   (`runtime.project_view_scoped`), so folds stand in for the rows they
   replaced.
4. `prompt.handed` leaves out two kinds of row. A strategy with a horizon reads
   the transcript itself, so its view ends with the turn's own opening rows,
   which the turn sends as its prompt. And a `capabilities changed` note repeats
   a system prompt the new conversation is not opened with: its agent definition
   and context blocks are written from the current ones.
5. `prompt.history` writes them oldest first inside `<earlier-conversation>`,
   without a row's own thinking. What a model of another provider showed of its
   thinking is assistant text by then, as the session's projection carries it to
   any model of a different provider. Each attachment the agent takes follows
   the row it came with, as a block of its own, so the frames a strategy such as
   `snapcompact` rendered reach the agent's model as pictures. An attachment the
   agent does not take is counted in the row's text.

When the conversation already holds the session's turns, `session_agent` puts
ahead of the prompt the rows the transcript gained since the conversation last
read it: every row after the saved `through`, except the turn's own opening
rows. `prompt.since` writes them inside `<since-your-last-turn>`. That is how
the agent reads the results of calls a crash cut off, a shell command's receipt
or a note written while the session rested, a switch note, and a message a hook
blocked. A turn whose worker was killed before it could say how far it read
leaves `through` behind, so the next turn repeats that turn's rows there.

## Request boundaries

A model's own loop builds a request at the start of a turn and after each tool
result. An agent builds its own requests, so the driver treats the same two
points as boundaries: before the first prompt, and after a python result is
stored and before the agent reads it.

- **Settings.** `refresh` runs there, as in the model loop. It arms the kernel's
  rest timer, so a kernel is released while the agent thinks for long and
  acquired again at the next call. A model switch a parent queued applies there
  too. While the profile still names the agent, the driver asks for the new
  `model` with `session/set_config_option` and does not wait for the answer, and
  the agent reads the switch note with the python result. The next turn sets the
  model again, since nobody read whether the agent took it. A switch to a
  profile a model runs ends the agent's part of the turn: the result is
  answered, the prompt is cancelled, `session_agent.run` returns `Native`, and
  `session_run` goes on in `loop.run` from the transcript. A switch to another
  profile that an agent runs is not applied at a boundary, in a model's turn
  either (`session_switch.waits_for_turn`): an agent's conversation cannot take
  over a turn midway. It stays queued, a note says so when it is queued, and the
  session applies it as the turn ends, so the next turn opens a conversation
  with that agent from the transcript.
- **What joined the turn.** After a python result the driver takes every row
  that joins a running turn. Rows that only ride along (`turn.rides`: a note, a
  shell receipt, a finished job) are appended to the result's text. Rows that
  ask for an answer (a person's or an agent's words, an event) become one
  further `session/prompt`, which steers the agent. After an agent's own tool,
  and when a prompt ends, only rows that would start a turn are taken
  (`turn.steering_starters`), because nothing there carries a rider. The others
  stay in the inbox for the next result or turn.
- **`end_turn()`.** When a cell raised the quiet slot and nothing that asks for
  an answer joined, the driver answers the call, sends `session/cancel`, waits
  for the prompt's answer and ends the turn finished. Text the agent wrote after
  the result is not stored. The step's other cells come first, as in the model
  loop ([ending a turn](inbox.md#ending-a-turn-without-user-facing-output)):
  each one runs, and the turn goes on when one left output the agent's model has
  not read, unless a blocking question waits. An agent does not say which calls
  its model made together, so the driver goes by time (`driver.same_step`). A
  call that arrived before the last result went out, or within 300 ms after it,
  belongs to that result's step, since no model reads a result and answers it
  that fast. `omp` starts a step's calls together and announces each. The ending
  cell's result is held for 50 ms while other calls may arrive. A call that was
  announced and is still missing may be waiting for that result, so the driver
  then gives it and waits one more second. If the announced cell finishes
  silently, the driver holds its result instead so the agent cannot continue the
  prompt before cancellation. The driver does not wait for an unannounced call
  the agent makes in turn after the ending cell.
- **Hooks.** `Prompted` hooks are asked before the agent is contacted
  (`loop.prompt_hooks`). A block ends the turn with the message kept. `Stopping`
  hooks are asked when a prompt ends with nothing more to send, and before a
  quiet end (`loop.stop_hooks`). What they add is the agent's next prompt, at
  most eight times a turn. Hooks on a python call run as for a model's call.

Each time a prompt ends, its text is stored as a final answer before anything
else is sent. A turn that goes on stores a further answer.

A turn that an event from outside opened alone answers that event with the
agent's last reply (`driver.Finished`), which the session records through the
[external answer recorders](plugins.md) as it does a model's reply. A turn a
cell ended with `end_turn()`, or whose last prompt got no text, records none.

## Usage and context

Each prompt the agent answers is one `provider_requests` row of kind `turn`
(`session_agent.recorded`): the profile, provider `acp:<executable>`, the model,
the prompt's span and the tokens the agent reported. A prompt a later one
steered is recorded when its early answer arrives. A summary the agent writes is
a `summarizer` row. An agent names no price, so the rows carry no cost and add
nothing to the session's spend, while [usage totals](provider-requests.md) count
their tokens.

The answer's row does not carry those tokens for the footer. An agent counts a
prompt's tokens over every request it made for it, so a prompt with many tool
calls reports several times what the conversation holds, and past the window.
The row carries the size the agent last reported for the conversation this turn
(`driver.metadata`), marked as a size (`usage.Metadata.size`), so the clients
show it as a reported size with no cached share. A turn in which the agent
reported none carries no tokens.

`session_agent` records a [context snapshot](context.md) at the start of each
turn, again each time the agent reports what its conversation holds
(`usage_update`), and at the turn's end. Its sections are the instructions, the
python tool and the session's history as the strategy shows it, with the rows
the turn has written so far: what a new conversation would be handed, not a copy
of what the agent holds. So a cell that reads `commands.context()` sees the
turn's own rows and the size the agent last reported.

- **Size.** The agent's report is the size, as `reported_usage`. A conversation
  that holds the session's turns starts a turn at its last saved report, and a
  strategy's description of an estimate is replaced with the report's.
- **Request tokens.** `provider_input_tokens` stays empty. An agent counts a
  prompt's tokens over every request it made for it, so no figure is one
  request's input. The turn's end records the report again after the answer.
- **Media.** Pictures and clips are priced on the route's own limits, so
  `media_tokens` counts the clips a Gemini model on `agy` is sent.
- **Window.** `/compact-at` and the snapshot's `window` fall back to the size
  the agent named for the saved conversation, since no catalog lists an agent's
  model.

A session whose history was evicted reads as not prepared until its next turn,
and so does an agent session after a daemon restart.

## Compaction

The session's own compaction strategy folds the history of a session an agent
runs. Do not use an agent's own compaction command. The Albedo session stays the
same and the agent's conversation rotates.

[`agent_handoff.prepare`](../apps/albedo/src/albedo/session/routing/agent_handoff.gleam)
calls [`preparation.prepare`](compaction.md#request-preparation) with the agent
in the model's place:

| Callback    | For an agent                                                                                                                                                                                                             |
| ----------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `summarize` | A summary that replays the request is asked as the last prompt of the conversation that holds the turns. A summary of rows alone is asked in a conversation opened for it with no MCP server (`keeper.scratch`), as text |
| `cached`    | True while the agent's conversation holds the session's turns                                                                                                                                                            |
| `sizing`    | A request that ends with the session's newest row is the conversation as it stands: the agent's reported `used`, plus an estimate of the rows after `through`. Any other request, such as the prompt alone, is estimated |
| window      | The session's own window first. Then the strategy's. Then the agent's reported `size`, given as the route's model window                                                                                                 |
| `ask`       | A PreCompact hook's question is asked at the end of the agent's conversation                                                                                                                                             |

`ask.ask` sends such a prompt and keeps only the agent's text. It serves no
python call, answers a permission request as cancelled and refuses any other
request. The session's own model and effort are set on a scratch conversation
before it is asked.

A turn prepares the history before its first prompt, without the turn's own
opening rows, so a fold happens at a turn's start and never inside one:

1. A conversation that holds none of the session's turns is given the prepared
   history in `<earlier-conversation>`.
2. A conversation that holds them goes on when nothing was folded.
3. When a fold was saved, the conversation is retired (`keeper.retire` deletes
   its row and forgets it), a new one is opened, and its first prompt carries
   the fold and the rows kept after it.
4. A fold that failed leaves the conversation in use, tells the person in a note
   and logs a warning with the strategy's reason. A new conversation is then
   given the history as the saved state shows it.

A strategy can refuse a fold after it spent the agent's summary prompts, as
`rolling` does under a window barely larger than the instructions. A failed fold
is therefore not tried again until the conversation has grown
([`backoff`](../apps/albedo/src/albedo/agent/context/backoff.gleam)): by an
eighth of the tokens it held when the fold failed, at least 1,024, and by twice
as much after each further failure, up to as much again as it held. The measure
is the one the strategy's trigger reads (`agent_handoff.weight`). The keeper
holds the record, so it lasts until the conversation is retired or the session
unloads. `/compact` always tries.

A summary prompt the agent refuses, or answers only with its own executor error,
is asked once more (`agent_handoff.summarize`). A stop, a dead agent or a silent
one is not.

`/compact` works the same way through `session_agent.compact`: it folds now,
publishes the compaction as the model loop does, and retires the conversation so
the next turn opens one from the fold. PreCompact and PostCompact
[hooks](hooks.md) run in both, since `preparation.prepare` asks them.

A conversation nothing reads again is closed with `session/close` when the agent
advertises `sessionCapabilities.close`: a retired one (`keeper.retire`), the one
a session held when its profile changed (`session_agent.release`), and a scratch
one once it was asked (`keeper.dismiss`), or at the next turn when the worker
that asked died first. Closing makes the agent stop work there and free what it
holds open. ACP has no call that deletes a conversation, and `agy` 1.5.30 still
lists and resumes one after closing it, so its store keeps them. A conversation
of a session that was deleted or rewound while its agent was not running is not
closed.

### Branch summaries

The summary of the rows a [rewind](sessions.md) would remove is written by the
session's agent (`session_agent.summarize`, `agent_handoff.branch`). It is the
request a model is sent (`loop.branch_request`), asked as text in a scratch
conversation that holds only those rows and has no MCP server, and recorded as a
`summarizer` request. The session's own conversation is not asked, so the agent
that goes on after the rewind never read the question. The agent is started when
none runs. The summary is asked a second time when the agent refuses it, as a
fold's summary is.

## Requests outside a turn

[`session_provider.route`](../apps/albedo/src/albedo/session/history/session_provider.gleam)
answers where a session's own model requests go. For an agent profile that is
the profile `agent.fallback` names, with the fallback's own model, protocol and
saved effort. Titles and side questions use the route, record their requests
under the fallback profile, and project history for it. Without a fallback the
route is the extension's upstream, whose `stream` returns `types.Unsupported`.

`session_provider.configured_client` returns the route's upstream. Clip
admission and `/shake` read its image limits.

## In the clients

A client needs no code of its own for an agent session. It reads the same rows
and settings as for a model's session:

- **Setup.** The terminal's `/accounts` and the web client's providers page
  create and edit an agent profile through the
  [`providers` settings](settings.md#agent-launch-on-a-profile). A new setup
  [asks the agent](models.md#asking-the-agent) for its models before it is
  saved, signing the person in through the agent when it wants that. See the
  [terminal accounts screen](tui.md#accounts) and the
  [web accounts page](web.md#accounts-rotation-and-sign-in).
- **Model picker.** `GET /models?provider_profile=<name>` answers
  [what the agent reported](models.md#what-the-agent-reported), so both pickers
  list the agent's own models and each model's levels. It asks the agent when
  nothing was reported yet.
- **Tool calls.** A call of the agent's own tool is a tool row under the agent's
  name for it, with the agent's `title` and a `failed` status when the agent
  said so. The terminal shows the title beside the name (`toolSummary` and
  `toolCardHeader`), and the web client's
  [`ToolStep`](../web/src/lib/chat/ToolStep.svelte) marks the failure from
  `tool.status`, since such a call has no cell result that says it. A `python`
  call is an ordinary cell. A python call the agent announced and then failed
  itself never reached albedo, so it is stored the same way, as a failed
  `call_mcp_tool` row with the agent's words.

  The bridge stores a python call, so the agent's own report of that call must
  not be stored again. `driver.ours` knows it by `agy`'s `rawInput.ServerName`,
  or by a name or title that names albedo's server and `python` and nothing else
  (`wire.names_tool`): `mcp__albedo_python` (`omp`), `mcp_albedo.python`,
  `python (albedo MCP Server)`. A later update of a call often carries only its
  id, so the ids are kept for the turn (`State.served`). A shell command that
  runs the tool with arguments, as `omp` with its own tools on writes one, names
  more than the tool and is the agent's own call.

- **Usage.** The footer and the context inspector show the tokens the agent
  reported and no cost.

## Restart

A daemon restart cannot continue a turn an agent was running. When a session
loads at stage `model` or `tool` and `session_provider.runs_agent` is true,
`session.register_session` sets its stage to `interrupted` in the write that
registers it, and the session does not resume. Its next turn starts a new agent
process and resumes the saved conversation.

## What an agent turn does not do

- It sends no request of Albedo's, so extensions hear no `CallSent`, and its
  request rows match no request Albedo builds.
- It does not read history a `/shake` rewrote. The agent keeps what it was sent.
- Permission requests are answered with the `allow_once` option
  (`driver.allow_once`).

A stopped turn sends `session/cancel` and waits two seconds for the prompt's
answer (`driver.stop`). A turn that ends while a python call is being served, as
one stopped while its cell ran, does the same before it fails (`driver.serve`):
the agent otherwise waits for the call's result, is told that no turn is
running, and works on.

## Check it live

1. Add an agent profile to a private home, as the
   [guide](../extensions/acp/guide.md) shows.
2. Start a daemon on that home and read `GET /models?provider_profile=<name>`.
   It lists the agent's models before any turn.
3. Submit a turn that needs python.
4. Read the transcript: the user row, a `python` call, its result, and the
   agent's answer.

To see the sign-in without signing `agy` out, give the profile's agent an `env`
with `HOME` set to an empty directory and `PATH` starting with a directory that
holds a script named `open` which only records its arguments. `agy` then finds
no sign-in and runs that `open` with its onboarding address.

[`acp_probe`](../apps/albedo/test/albedo/manual/acp_probe.gleam) and
[`acp_turn_probe`](../apps/albedo/test/albedo/manual/acp_turn_probe.gleam) run
the lower layers against a real agent without a session.

## Related pages

- [All topics](README.md)
- [Models](models.md#agent-profiles)
- [Agent launch on a profile](settings.md#agent-launch-on-a-profile)
- [Sessions](sessions.md)
- [ACP adapter](acp.md)
- [`acp` extension](../extensions/acp/README.md)
