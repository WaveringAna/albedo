//// One session's agent across its turns: the agent's process and the
//// conversation open in it. A session starts a keeper with itself as owner
//// and each agent turn asks it to `open`. The keeper starts the agent when
//// none runs, picks the session's conversation up again or opens a new one,
//// and holds it to the session's model and mode. A turn that is stopped
//// leaves the agent as it was, and the keeper ends with its owner.

import albedo/agent/acp_client/agent_file
import albedo/agent/acp_client/bridge
import albedo/agent/acp_client/connection.{type Connection}
import albedo/agent/acp_client/jsonrpc
import albedo/agent/acp_client/options
import albedo/agent/acp_client/sign_in.{type SignIn}
import albedo/agent/acp_client/wire
import albedo/agent/context/backoff
import albedo/records/storage/sessions/agent_conversations.{
  type Context, type Conversation, Conversation,
}
import albedo/records/turn
import albedo_bytes/ids
import albedo_clock
import albedo_sdk/store
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// The version albedo names itself by to an agent.
const client_version = "1"

const initialize_wait_ms = 30_000

/// A new or resumed conversation connects to its MCP servers before it
/// answers.
const conversation_wait_ms = 120_000

const option_wait_ms = 30_000

const close_wait_ms = 5000

/// How long an agent that was closed may take to be gone.
const end_wait_ms = 5000

/// How long an agent that already answered everything may take to say so.
const quiet_wait_ms = 250

/// How long an agent may take to answer a prompt it was cancelled out of
/// before the next turn gives it up and starts another.
const drain_wait_ms = 10_000

/// What a turn asks of the session's agent.
pub type Spec {
  Spec(
    ledger: store.Store,
    /// The albedo session.
    session: String,
    /// The saved profile that names the agent.
    profile: String,
    /// A launch that differs from the running agent's replaces that agent.
    launch: connection.Launch,
    /// System prompt text for a new conversation, when there is any.
    system: String,
    wanted: List(options.Wanted),
    /// Told the options the agent reports for a conversation, as it reports
    /// them and before any is set, so a turn whose model the agent refuses
    /// still learns what it offers.
    offered: fn(List(wire.ConfigOption)) -> Nil,
    /// What to do when the agent refuses a conversation until someone has
    /// signed in to it.
    sign_in: SignIn,
  )
}

/// The agent ready for a turn.
pub type Opened {
  Opened(
    agent: Connection,
    about: wire.Agent,
    /// The agent's id for the conversation, and what its MCP address names
    /// it by.
    conversation: String,
    token: String,
    /// Whether the conversation is new, so the agent holds none of the
    /// session's earlier turns.
    fresh: Bool,
    /// The newest transcript row the conversation holds, when a turn that
    /// ended in it said (`caught_up`).
    through: Option(Int),
    /// What the agent last reported the conversation to hold.
    context: Option(Context),
    /// The fold of the session's history that last failed, while none has
    /// gone through since (`unfolded`).
    unfolded: Option(backoff.Failed),
    /// The spec's system text when the conversation is new and the agent
    /// could not take it as a system prompt.
    unsaid: Option(String),
  )
}

pub type Failure {
  /// The turn was stopped while the agent was being readied.
  Stopped
  Failed(reason: String)
}

pub opaque type Keeper {
  Keeper(
    subject: Subject(Message),
    pid: Pid,
    /// Told the worker that stopped waiting for what it asked. The keeper
    /// reads it while that worker's request waits on a sign-in, which can
    /// take minutes and which nothing else would end.
    stops: Subject(Pid),
  )
}

/// A conversation of its own in the session's agent, for one question
/// asked apart from the session's: it is given no MCP server, so the agent
/// has no python tool in it, and it is not saved.
pub type Scratch {
  Scratch(agent: Connection, conversation: String)
}

type Message {
  Open(Spec, Subject(Result(Opened, String)))
  OpenScratch(Spec, Subject(Result(Scratch, String)))
  Retire(store.Store, String)
  Dismiss(conversation: String)
  Told
  Reported(Context)
  Settled(through: Int)
  Unfolded(Option(backoff.Failed))
  Doubt(option: String)
  Noticed(List(wire.ConfigOption))
  Close
  /// `Close`, staying until the agent's process is gone.
  End
  OwnerDown
  AgentDown
  FromAgent(connection.Event)
  /// A worker stopped waiting for a request that is already answered.
  Withdrawn
}

/// A conversation open in the running agent, and the session it is saved
/// as. A new one is saved once the agent has taken a turn's first prompt:
/// until then it holds none of the session's history, and a later turn must
/// not take it for one that does.
type Held {
  Held(
    conversation: Conversation,
    options: List(wire.ConfigOption),
    ledger: store.Store,
    session: String,
    saved: Bool,
  )
}

type Running {
  Running(
    agent: Connection,
    down: Monitor,
    launch: connection.Launch,
    about: wire.Agent,
    held: Option(Held),
    /// What names the MCP address the process was first given. Each later
    /// conversation is given the same address: an agent keeps a server's
    /// name for the first address it came with, and names a second address
    /// differently from what the instructions call it.
    token: Option(String),
    /// Scratch conversations opened in the agent and not dismissed yet.
    asides: List(String),
  )
}

type State {
  State(
    subject: Subject(Message),
    owner: Pid,
    owner_down: Monitor,
    events: Subject(connection.Event),
    stops: Subject(Pid),
    running: Option(Running),
    /// Kept with the keeper, so an agent started again does not forget it.
    unfolded: Option(backoff.Failed),
  )
}

/// Starts a keeper that ends, with its agent, when `owner` exits. It runs
/// no agent until the first `open`.
pub fn start(owner: Pid) -> Keeper {
  let ready = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      let subject = process.new_subject()
      let stops = process.new_subject()
      process.send(ready, #(subject, stops))
      loop(State(
        subject:,
        owner:,
        owner_down: process.monitor(owner),
        events: process.new_subject(),
        stops:,
        running: None,
        unfolded: None,
      ))
    })
  let #(subject, stops) = process.receive_forever(ready)
  Keeper(subject, pid, stops)
}

/// `held` while its process runs, else a new keeper for `owner`. A keeper
/// that died took its agent with it, and nothing else starts another.
pub fn living(held: Option(Keeper), owner: Pid) -> Keeper {
  case held {
    Some(keeper) ->
      case process.is_alive(keeper.pid) {
        True -> keeper
        False -> start(owner)
      }
    None -> start(owner)
  }
}

/// Readies the agent for a turn of the calling process, which may be
/// stopped meanwhile (`turn.select_stop`).
pub fn open(keeper: Keeper, spec: Spec) -> Result(Opened, Failure) {
  asked(keeper, Open(spec, _))
}

/// Sends the keeper a request and waits for its answer, for the keeper's
/// exit and for the calling worker's stop.
fn asked(
  keeper: Keeper,
  request: fn(Subject(Result(a, String))) -> Message,
) -> Result(a, Failure) {
  let reply = process.new_subject()
  let gone = process.monitor(keeper.pid)
  process.send(keeper.subject, request(reply))
  let answer =
    process.new_selector()
    |> process.select_map(reply, result.map_error(_, Failed))
    |> process.select_specific_monitor(gone, fn(_) {
      Error(Failed("the session's agent keeper stopped"))
    })
    |> turn.select_stop(Error(Stopped))
    |> process.selector_receive_forever
  process.demonitor_process(gone)
  case answer {
    Error(Stopped) -> process.send(keeper.stops, process.self())
    _ -> Nil
  }
  answer
}

/// Opens a conversation apart from the session's, held to `spec`'s
/// settings, starting the agent when none runs. The calling process may be
/// stopped meanwhile, as in `open`.
pub fn scratch(keeper: Keeper, spec: Spec) -> Result(Scratch, Failure) {
  asked(keeper, OpenScratch(spec, _))
}

/// Forgets `session`'s conversation: its saved row, and the one held open.
/// The session's next `open` begins a new one, which holds none of its
/// turns. A running agent that takes `session/close` is told to close the
/// old one, since nothing reads it again.
pub fn retire(keeper: Keeper, ledger: store.Store, session: String) -> Nil {
  process.send(keeper.subject, Retire(ledger, session))
}

/// Says a scratch conversation was asked what it was opened for, so an
/// agent that takes `session/close` is told to close it.
pub fn dismiss(keeper: Keeper, scratch: Scratch) -> Nil {
  process.send(keeper.subject, Dismiss(scratch.conversation))
}

/// Says the agent took the first prompt a turn sent the conversation `open`
/// answered, so a later turn finds it holding the session's earlier turns.
pub fn told(keeper: Keeper) -> Nil {
  process.send(keeper.subject, Told)
}

/// Keeps what the agent reported the conversation to hold.
pub fn reported(keeper: Keeper, context: Context) -> Nil {
  process.send(keeper.subject, Reported(context))
}

/// Says a turn ended in the conversation with `through` the transcript's
/// newest row: the agent wrote or was sent every row up to it.
pub fn caught_up(keeper: Keeper, through: Int) -> Nil {
  process.send(keeper.subject, Settled(through))
}

/// Says a turn asked the agent to change `option` and did not wait for its
/// answer, so what the conversation holds it to is not known: the next
/// `open` sets it again, whatever the session wants then.
pub fn doubt(keeper: Keeper, option: String) -> Nil {
  process.send(keeper.subject, Doubt(option))
}

/// Keeps the options the agent reported for the conversation while a turn
/// ran in it, so the next `open` compares the session's settings with them.
pub fn noticed(keeper: Keeper, options: List(wire.ConfigOption)) -> Nil {
  process.send(keeper.subject, Noticed(options))
}

/// Keeps the fold of the session's history that failed, or None once one
/// was tried and did not fail. Retiring the conversation forgets it too.
pub fn unfolded(keeper: Keeper, failed: Option(backoff.Failed)) -> Nil {
  process.send(keeper.subject, Unfolded(failed))
}

/// Ends the agent and the keeper.
pub fn close(keeper: Keeper) -> Nil {
  process.send(keeper.subject, Close)
}

/// `close`, answering once the agent's program was killed, or after
/// `end_wait_ms` when it was not by then.
pub fn end(keeper: Keeper) -> Nil {
  let gone = process.monitor(keeper.pid)
  process.send(keeper.subject, End)
  let _ended =
    process.new_selector()
    |> process.select_specific_monitor(gone, fn(_) { Nil })
    |> process.selector_receive(end_wait_ms + 1000)
  process.demonitor_process(gone)
}

fn loop(state: State) -> Nil {
  let selector =
    process.new_selector()
    |> process.select(state.subject)
    |> process.select_specific_monitor(state.owner_down, fn(_) { OwnerDown })
    |> process.select_map(state.events, FromAgent)
    |> process.select_map(state.stops, fn(_) { Withdrawn })
  let selector = case state.running {
    Some(running) ->
      process.select_specific_monitor(selector, running.down, fn(_) {
        AgentDown
      })
    None -> selector
  }
  case process.selector_receive_forever(selector) {
    Close | OwnerDown -> stop(state)
    End -> ended(state)
    OpenScratch(spec, reply) ->
      answered(scratched(state, spec, asker(reply)), reply)
    Open(spec, reply) -> answered(opened(state, spec, asker(reply)), reply)
    told -> loop(noted(state, told))
  }
}

/// Sends a request's answer, and goes on unless the owner left while the
/// agent was being readied: nothing will use the agent then.
fn answered(
  outcome: #(State, Result(a, String)),
  reply: Subject(Result(a, String)),
) -> Nil {
  let #(state, outcome) = outcome
  process.send(reply, outcome)
  case process.is_alive(state.owner) {
    True -> loop(state)
    False -> stop(state)
  }
}

/// `state` after a message that asks for no answer.
fn noted(state: State, told: Message) -> State {
  case told {
    AgentDown -> State(..state, running: None)
    Unfolded(failed) -> State(..state, unfolded: failed)
    FromAgent(event) -> {
      heard(state, event)
      state
    }
    Retire(ledger, session) -> retired(state, ledger, session)
    Dismiss(conversation) -> dismissed(state, conversation)
    Close | End | OwnerDown | Open(..) | OpenScratch(..) | Withdrawn -> state
    Told | Reported(_) | Settled(_) | Doubt(_) | Noticed(_) ->
      holding(state, learned(_, told))
  }
}

/// `held` after a turn said something of the conversation.
fn learned(held: Held, told: Message) -> Held {
  case told {
    Told -> saved(Held(..held, saved: True))
    Reported(context) ->
      Held(
        ..held,
        conversation: Conversation(..held.conversation, context: Some(context)),
      )
    Settled(through) -> {
      let held =
        Held(
          ..held,
          conversation: Conversation(
            ..held.conversation,
            through: Some(through),
          ),
        )
      case held.saved {
        True -> saved(held)
        False -> held
      }
    }
    // No value an option may be set to is empty, so the next turn asks.
    Doubt(option) ->
      Held(..held, options: options.applied(held.options, option, ""))
    Noticed(options) -> Held(..held, options:)
    _ -> held
  }
}

/// `state` without `session`'s conversation: its row is deleted, and a
/// running agent is told to close it.
fn retired(state: State, ledger: store.Store, session: String) -> State {
  let conversation = case state.running {
    Some(Running(held: Some(held), ..)) -> Some(held.conversation.id)
    _ ->
      agent_conversations.load(ledger, session)
      |> result.unwrap(None)
      |> option.map(fn(saved) { saved.id })
  }
  // A row that stays is the old conversation resumed by the next turn,
  // which is what a failed forget leaves.
  let _forgotten = agent_conversations.forget(ledger, session)
  case state.running, conversation {
    Some(running), Some(conversation) -> closed(state, running, conversation)
    _, _ -> Nil
  }
  State(
    ..state,
    running: option.map(state.running, fn(running) {
      Running(..running, held: None)
    }),
    unfolded: None,
  )
}

/// `state` after a scratch conversation was asked its question.
fn dismissed(state: State, conversation: String) -> State {
  case state.running {
    None -> state
    Some(running) -> {
      let #(mine, others) =
        list.partition(running.asides, fn(aside) { aside == conversation })
      list.each(mine, closed(state, running, _))
      State(..state, running: Some(Running(..running, asides: others)))
    }
  }
}

/// `state` with the conversation it holds changed by `change`.
fn holding(state: State, change: fn(Held) -> Held) -> State {
  State(
    ..state,
    running: option.map(state.running, fn(running) {
      Running(..running, held: option.map(running.held, change))
    }),
  )
}

/// `held` recorded as its session's conversation. A failed write leaves it
/// unsaved, so the next turn finds it new and sends the history again.
fn saved(held: Held) -> Held {
  case agent_conversations.save(held.ledger, held.session, held.conversation) {
    Ok(Nil) -> held
    Error(_) -> Held(..held, saved: False)
  }
}

fn stop(state: State) -> Nil {
  case state.running {
    Some(running) -> connection.close(running.agent)
    None -> Nil
  }
}

/// `stop`, returning once the agent's process is gone or `end_wait_ms`
/// passed.
fn ended(state: State) -> Nil {
  stop(state)
  case state.running {
    Some(running) -> {
      let _down =
        process.new_selector()
        |> process.select_specific_monitor(running.down, fn(_) { Nil })
        |> process.selector_receive(end_wait_ms)
      Nil
    }
    None -> Nil
  }
}

/// What the agent sends while no turn listens: before its first turn, and
/// while a turn readies it. Nothing reads its reports then, and a request is
/// refused so the agent does not wait. After a turn its events still go to
/// that turn's worker, until the next `open` takes them back.
fn heard(state: State, event: connection.Event) -> Nil {
  case event, state.running {
    connection.Requested(id, method, _), Some(running) ->
      connection.refuse(
        running.agent,
        id,
        -32_601,
        "albedo does not serve " <> method <> " outside a turn",
      )
    _, _ -> Nil
  }
}

/// The process that waits for `reply`, which made it.
fn asker(reply: Subject(a)) -> Option(Pid) {
  process.subject_owner(reply) |> option.from_result
}

fn matching(state: State, spec: Spec) -> State {
  case state.running {
    Some(running) if running.launch != spec.launch -> replaced(state, running)
    _ -> state
  }
}

fn opened(
  state: State,
  spec: Spec,
  asker: Option(Pid),
) -> #(State, Result(Opened, String)) {
  let state = matching(state, spec)
  let state = case state.running {
    Some(running) ->
      case drained(state, running) {
        True -> State(..state, running: Some(Running(..running, asides: [])))
        False -> replaced(state, running)
      }
    None -> state
  }
  case started(state, spec) {
    Error(why) -> #(State(..state, running: None), Error(why))
    Ok(running) ->
      case conversed(state, running, spec, asker) {
        Ok(held) -> {
          let fresh = !held.saved
          let unsaid = case fresh, running.about.appends_system_prompt {
            True, False if spec.system != "" -> Some(spec.system)
            _, _ -> None
          }
          #(
            State(
              ..state,
              running: Some(
                Running(
                  ..running,
                  held: Some(held),
                  token: Some(held.conversation.token),
                ),
              ),
            ),
            Ok(Opened(
              agent: running.agent,
              about: running.about,
              conversation: held.conversation.id,
              token: held.conversation.token,
              fresh:,
              through: held.conversation.through,
              context: held.conversation.context,
              unfolded: state.unfolded,
              unsaid:,
            )),
          )
        }
        // The agent may be gone or half way through a request it will still
        // answer, so the next turn starts another.
        Error(why) -> {
          process.demonitor_process(running.down)
          connection.close(running.agent)
          #(State(..state, running: None), Error(why))
        }
      }
  }
}

/// `state` without its agent, which is ended: the next step starts another.
fn replaced(state: State, running: Running) -> State {
  process.demonitor_process(running.down)
  connection.close(running.agent)
  State(..state, running: None)
}

/// Whether the agent has answered everything earlier turns asked of it. A
/// prompt that was cancelled, or whose turn was killed, can still be
/// reporting: nothing in a report says which prompt it belongs to, but
/// every report of a prompt comes before its answer. So the next turn
/// waits for those answers, with the keeper taking the reports, and its
/// own prompt then hears only its own. A prompt nobody cancelled is
/// cancelled here. False for an agent that does not answer in time.
fn drained(state: State, running: Running) -> Bool {
  connection.listen(running.agent, state.events)
  // A scratch conversation nobody dismissed was being asked by a worker
  // that died. Closing it stops its prompt.
  list.each(running.asides, closed(state, running, _))
  let quiet = connection.quiet(running.agent)
  case hushed(state, running, quiet, quiet_wait_ms) {
    True -> True
    False -> {
      case running.held {
        Some(held) ->
          connection.notify(
            running.agent,
            wire.cancel_method,
            wire.cancel(held.conversation.id),
          )
        None -> Nil
      }
      hushed(state, running, quiet, drain_wait_ms)
    }
  }
}

type Hush {
  Hushed
  Stirred(connection.Event)
  Lost
}

/// Waits `timeout_ms` for `quiet`, dropping what the agent reports
/// meanwhile and refusing what it asks.
fn hushed(
  state: State,
  running: Running,
  quiet: Subject(Nil),
  timeout_ms: Int,
) -> Bool {
  hushed_until(state, running, quiet, albedo_clock.monotonic_ms() + timeout_ms)
}

fn hushed_until(
  state: State,
  running: Running,
  quiet: Subject(Nil),
  deadline_ms: Int,
) -> Bool {
  let received =
    process.new_selector()
    |> process.select_map(quiet, fn(_) { Hushed })
    |> process.select_map(state.events, Stirred)
    |> process.select_specific_monitor(state.owner_down, fn(_) { Lost })
    |> process.selector_receive(int.max(
      0,
      deadline_ms - albedo_clock.monotonic_ms(),
    ))
  case received {
    Ok(Hushed) -> True
    Ok(Stirred(connection.Ended(_))) | Ok(Lost) | Error(Nil) -> False
    Ok(Stirred(event)) -> {
      heard(State(..state, running: Some(running)), event)
      hushed_until(state, running, quiet, deadline_ms)
    }
  }
}

/// A conversation of its own in the running agent, started when none runs,
/// with no MCP server and at `spec`'s settings.
fn scratched(
  state: State,
  spec: Spec,
  asker: Option(Pid),
) -> #(State, Result(Scratch, String)) {
  let state = matching(state, spec)
  case started(state, spec) {
    Error(why) -> #(State(..state, running: None), Error(why))
    Ok(running) -> {
      let admitted =
        admitted(
          state,
          running,
          spec,
          asker,
          wire.new_session_method,
          wire.new_session(spec.launch.cwd, [], append(running, spec)),
        )
      use <- abandoned(state, running, admitted)
      let begun = {
        use answer <- result.try(
          result.map_error(admitted, unadmitted(
            "opening a conversation with the agent",
            _,
          )),
        )
        use wire.Opened(id, options) <- result.try(
          decode.run(answer, wire.opened())
          |> result.replace_error(
            "the agent's new conversation could not be read",
          ),
        )
        spec.offered(options)
        settled(
          state,
          running,
          Held(
            Conversation(spec.profile, id, "", None, None),
            options,
            spec.ledger,
            spec.session,
            False,
          ),
          spec,
          list.length(spec.wanted),
        )
      }
      // One that could not be held to the settings is asked nothing.
      let asides = case begun {
        Ok(held) -> [held.conversation.id, ..running.asides]
        Error(_) -> running.asides
      }
      #(
        State(..state, running: Some(Running(..running, asides:))),
        result.map(begun, fn(held) {
          Scratch(running.agent, held.conversation.id)
        }),
      )
    }
  }
}

/// The running agent, started and greeted when none runs.
fn started(state: State, spec: Spec) -> Result(Running, String) {
  case state.running {
    Some(running) -> {
      connection.listen(running.agent, state.events)
      Ok(running)
    }
    None -> {
      use agent <- result.try(connection.start(
        spec.launch,
        process.self(),
        state.events,
      ))
      let greeted = {
        use answer <- result.try(
          connection.call(
            agent,
            wire.initialize_method,
            wire.initialize(client_version),
          )
          |> await(state, agent, _, initialize_wait_ms)
          |> result.map_error(explain("the agent's greeting", _)),
        )
        use about <- result.try(
          decode.run(answer, wire.agent())
          |> result.replace_error("the agent's greeting could not be read"),
        )
        case about.http_mcp {
          True -> Ok(about)
          False ->
            Error(
              "the agent takes no MCP server over HTTP, so it could not reach albedo's python tool",
            )
        }
      }
      case greeted {
        Ok(about) ->
          Ok(
            Running(
              agent:,
              down: process.monitor(connection.pid(agent)),
              launch: spec.launch,
              about:,
              held: None,
              token: None,
              asides: [],
            ),
          )
        Error(why) -> {
          connection.close(agent)
          Error(why)
        }
      }
    }
  }
}

/// The session's conversation in the running agent: the one already open,
/// else the saved one resumed, else a new one.
fn conversed(
  state: State,
  running: Running,
  spec: Spec,
  asker: Option(Pid),
) -> Result(Held, String) {
  use held <- result.try(case running.held {
    Some(held) if held.conversation.profile == spec.profile -> Ok(held)
    _ -> {
      use saved <- result.try(agent_conversations.load(
        spec.ledger,
        spec.session,
      ))
      use resumed <- result.try(case saved {
        Some(conversation)
          if conversation.profile == spec.profile && running.about.resumes
        -> resumed(state, running, spec, asker, conversation)
        _ -> Ok(None)
      })
      case resumed {
        Some(held) -> Ok(held)
        None -> begun(state, running, spec, asker)
      }
    }
  })
  settled(state, running, held, spec, list.length(spec.wanted))
}

fn servers(token: String) -> Result(List(wire.McpServer), String) {
  case bridge.address(token) {
    Ok(address) -> Ok([wire.HttpMcp(agent_file.server, address, [])])
    Error(Nil) ->
      Error(
        "albedo's listener for agents is not running, so the agent could not reach the python tool; restart the daemon",
      )
  }
}

fn append(running: Running, spec: Spec) -> Option(String) {
  case running.about.appends_system_prompt, spec.system {
    False, _ | _, "" -> None
    True, text -> Some(text)
  }
}

/// The saved conversation, resumed. None when the agent no longer has it.
fn resumed(
  state: State,
  running: Running,
  spec: Spec,
  asker: Option(Pid),
  conversation: Conversation,
) -> Result(Option(Held), String) {
  use servers <- result.try(servers(conversation.token))
  let answer =
    admitted(
      state,
      running,
      spec,
      asker,
      wire.resume_method,
      wire.resume_session(
        conversation.id,
        spec.launch.cwd,
        servers,
        append(running, spec),
      ),
    )
  case answer {
    Ok(result) -> {
      let options = decode.run(result, wire.options()) |> result.unwrap([])
      spec.offered(options)
      Ok(Some(Held(conversation, options, spec.ledger, spec.session, True)))
    }
    Error(Unanswered(connection.Refused(_))) -> Ok(None)
    Error(other) ->
      Error(unadmitted("resuming the agent's conversation", other))
  }
}

/// A new conversation, not yet recorded as the session's (`saved`).
fn begun(
  state: State,
  running: Running,
  spec: Spec,
  asker: Option(Pid),
) -> Result(Held, String) {
  let token = option.lazy_unwrap(running.token, fn() { ids.random_hex(16) })
  use servers <- result.try(servers(token))
  use answer <- result.try(
    admitted(
      state,
      running,
      spec,
      asker,
      wire.new_session_method,
      wire.new_session(spec.launch.cwd, servers, append(running, spec)),
    )
    |> result.map_error(unadmitted("opening a conversation with the agent", _)),
  )
  use wire.Opened(id, options) <- result.map(
    decode.run(answer, wire.opened())
    |> result.replace_error("the agent's new conversation could not be read"),
  )
  spec.offered(options)
  Held(
    Conversation(spec.profile, id, token, None, None),
    options,
    spec.ledger,
    spec.session,
    False,
  )
}

/// Tells an agent that takes `session/close` to close `conversation`: the
/// agent stops what it was doing there and frees what it held open for it.
/// Nothing depends on the answer.
fn closed(state: State, running: Running, conversation: String) -> Nil {
  use <- bool.guard(!running.about.closes, Nil)
  let _answer =
    connection.call(
      running.agent,
      wire.close_method,
      wire.close_session(conversation),
    )
    |> await(state, running.agent, _, close_wait_ms)
  Nil
}

/// `held` with each wanted setting that differed set, one at a time, since
/// one setting can change what another offers. `rounds` bounds an agent
/// that accepts a value and reports the old one.
fn settled(
  state: State,
  running: Running,
  held: Held,
  spec: Spec,
  rounds: Int,
) -> Result(Held, String) {
  case options.changes(held.options, spec.wanted), rounds > 0 {
    [], _ | _, False -> Ok(held)
    [#(option, value), ..], True -> {
      use answer <- result.try(
        connection.call(
          running.agent,
          wire.set_option_method,
          wire.set_option(held.conversation.id, option, value),
        )
        |> await(state, running.agent, _, option_wait_ms)
        |> result.map_error(explain(
          "setting the agent's " <> option <> " to " <> value,
          _,
        )),
      )
      let options = case decode.run(answer, wire.options()) {
        Ok([_, ..] as reported) -> {
          spec.offered(reported)
          reported
        }
        _ -> options.applied(held.options, option, value)
      }
      settled(state, running, Held(..held, options:), spec, rounds - 1)
    }
  }
}

/// Why a request that opens a conversation got no answer to use.
type Unadmitted {
  /// What the agent, or its silence, answered.
  Unanswered(connection.Failure)
  /// The agent wants a sign-in that did not happen. `why` says what to do.
  /// A `pending` one left the agent still waiting for the person, so the
  /// agent has to be ended.
  SignedOut(why: String, pending: Bool)
}

fn unadmitted(what: String, failure: Unadmitted) -> String {
  case failure {
    Unanswered(failure) -> explain(what, failure)
    SignedOut(why, _) -> why
  }
}

/// Sends a request that opens a conversation and waits for its answer. An
/// agent that refuses it until someone has signed in is asked to sign the
/// person in (`spec.sign_in`), and is then sent the request once more.
fn admitted(
  state: State,
  running: Running,
  spec: Spec,
  asker: Option(Pid),
  method: String,
  params: Json,
) -> Result(Dynamic, Unadmitted) {
  let send = fn() {
    connection.call(running.agent, method, params)
    |> await(state, running.agent, _, conversation_wait_ms)
  }
  case send() {
    Error(connection.Refused(jsonrpc.Rejection(code:, ..)))
      if code == wire.auth_required
    -> {
      use _ <- result.try(signed_in(state, running, spec.sign_in, asker))
      case send() {
        Error(connection.Refused(jsonrpc.Rejection(code:, message:, ..)))
          if code == wire.auth_required
        ->
          Error(SignedOut(
            advised(
              "the agent still asks for a sign-in after one finished",
              spec.sign_in.advice,
              message,
            ),
            False,
          ))
        answer -> result.map_error(answer, Unanswered)
      }
    }
    answer -> result.map_error(answer, Unanswered)
  }
}

/// Has the agent sign the person in, by the first way it advertises.
fn signed_in(
  state: State,
  running: Running,
  how: SignIn,
  asker: Option(Pid),
) -> Result(Nil, Unadmitted) {
  let by_hand = fn(advice) {
    Error(SignedOut("the agent is not signed in. " <> advice, False))
  }
  case how, running.about.auth_methods {
    sign_in.ByHand(advice), _ | sign_in.ThroughAgent(advice:, ..), [] ->
      by_hand(advice)
    sign_in.ThroughAgent(advice:, patience_ms:, waiting:), [method, ..] -> {
      let reply =
        connection.call(
          running.agent,
          wire.authenticate_method,
          wire.authenticate(method),
        )
      waiting()
      let answer =
        await_until(
          state,
          running.agent,
          reply,
          albedo_clock.monotonic_ms() + patience_ms,
          asker,
        )
      case answer {
        Ok(_) -> Ok(Nil)
        Error(connection.Refused(rejection)) ->
          Error(SignedOut(
            advised("the agent's sign-in failed", advice, rejection.message),
            False,
          ))
        Error(connection.TimedOut) ->
          Error(SignedOut(
            "nobody finished the agent's sign-in in time. " <> advice,
            True,
          ))
        Error(connection.Gone(why)) -> Error(SignedOut(why, True))
      }
    }
  }
}

/// What went wrong, what to do by hand, and last the agent's own words,
/// which end as the agent ended them.
fn advised(what: String, advice: String, said: String) -> String {
  what <> ". " <> advice <> " The agent said: " <> said
}

/// `go` unless the request left the agent waiting for a sign-in nobody is
/// finishing: the agent is ended then, since nothing else ends its wait.
fn abandoned(
  state: State,
  running: Running,
  admitted: Result(Dynamic, Unadmitted),
  go: fn() -> #(State, Result(a, String)),
) -> #(State, Result(a, String)) {
  case admitted {
    Error(SignedOut(why, True)) -> #(replaced(state, running), Error(why))
    _ -> go()
  }
}

type Awaited {
  Answered(Result(Dynamic, connection.Failure))
  Heard(connection.Event)
  OwnerGone
  /// The worker that asked stopped waiting, or is gone.
  AskerGone(Pid)
}

/// Waits for `reply`, refusing what the agent asks meanwhile. An owner that
/// exits ends the wait, since nothing will use the answer.
fn await(
  state: State,
  agent: Connection,
  reply: connection.Reply,
  timeout_ms: Int,
) -> Result(Dynamic, connection.Failure) {
  await_until(
    state,
    agent,
    reply,
    albedo_clock.monotonic_ms() + timeout_ms,
    None,
  )
}

/// `await`, to a deadline. With a `quitter`, the wait also ends once that
/// worker stopped waiting for the keeper (`asked`) or exited: a wait for a
/// person can take minutes, and the worker's turn may be stopped meanwhile.
fn await_until(
  state: State,
  agent: Connection,
  reply: connection.Reply,
  deadline_ms: Int,
  quitter: Option(Pid),
) -> Result(Dynamic, connection.Failure) {
  let selector =
    process.new_selector()
    |> process.select_map(reply, Answered)
    |> process.select_map(state.events, Heard)
    |> process.select_specific_monitor(state.owner_down, fn(_) { OwnerGone })
  let #(selector, watched) = case quitter {
    None -> #(selector, None)
    Some(worker) -> {
      let down = process.monitor(worker)
      #(
        selector
          |> process.select_map(state.stops, AskerGone)
          |> process.select_specific_monitor(down, fn(_) { AskerGone(worker) }),
        Some(down),
      )
    }
  }
  let received =
    process.selector_receive(
      selector,
      int.max(0, deadline_ms - albedo_clock.monotonic_ms()),
    )
  case watched {
    Some(down) -> process.demonitor_process(down)
    None -> Nil
  }
  let again = fn() { await_until(state, agent, reply, deadline_ms, quitter) }
  case received {
    Error(Nil) -> Error(connection.TimedOut)
    Ok(Answered(outcome)) -> outcome
    Ok(OwnerGone) -> Error(connection.Gone("the session ended"))
    Ok(AskerGone(worker)) if Some(worker) == quitter ->
      Error(connection.Gone("the agent's sign-in was given up"))
    // Another worker's stop, of a request answered long ago.
    Ok(AskerGone(_)) -> again()
    Ok(Heard(connection.Requested(id, method, _))) -> {
      connection.refuse(agent, id, -32_601, "albedo does not serve " <> method)
      again()
    }
    Ok(Heard(_)) -> again()
  }
}

fn explain(what: String, failure: connection.Failure) -> String {
  case failure {
    connection.Refused(rejection) ->
      what <> " was refused: " <> rejection.message
    connection.Gone(why) -> why
    connection.TimedOut -> what <> " went unanswered"
  }
}
