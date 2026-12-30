//// One turn run by an external agent. The agent owns its loop and its tools;
//// this module sends the prompt, stores and shows what the agent reports,
//// serves the python calls the agent makes over MCP, and delivers steering.
//// It runs in the turn's worker process.

import albedo/agent/acp_client/bridge
import albedo/agent/acp_client/connection.{type Connection}
import albedo/agent/acp_client/jsonrpc
import albedo/agent/acp_client/prompt
import albedo/agent/acp_client/wire
import albedo/agent/model_loop/loop.{type Failure, ModelStopped, RunFailed}
import albedo/agent/model_loop/tool_step.{type ToolStep}
import albedo/kernel/commands/tool_progress
import albedo/kernel/execution/result_view
import albedo/observation/events as view
import albedo/records/history/conversation
import albedo/records/turn
import albedo/records/usage/usage
import albedo_bytes/ids
import albedo_clock
import albedo_model as types
import albedo_model/size
import albedo_sdk/projection
import albedo_sdk/session_info
import albedo_sdk/transcript
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// How long a python call may hold its MCP request: a cell's own limit is an
/// hour, and the turn ending answers it sooner.
const python_wait_ms = 3_660_000

/// How long a stopped turn waits for the agent to confirm the cancel.
const cancel_wait_ms = 2000

/// How long a python call waits for the agent to announce it. An agent
/// reports a tool call on its own channel before it makes the MCP request,
/// and what it said before the call arrives on that channel too, so serving
/// the call after the announcement keeps the stored rows in order. An agent
/// that announces nothing is served after this much quiet.
const announce_wait_ms = 250

/// How soon after a python result an agent's next call belongs to the same
/// step as the one before: no model reads a result and writes a call in this
/// time, so an agent that runs a step's calls in turn made it.
const step_gap_ms = 300

/// How long the result of a cell that ended the turn waits for the other
/// cells the agent started with it.
const settle_ms = 50

/// How long a turn a cell ended waits for a call the agent announced and has
/// not made: one that runs a step's calls in turn makes it once the ending
/// cell's result is back.
const sibling_wait_ms = 1000

/// How long a python result waits for the agent to take the prompt that
/// carries its clips. An agent answers the prompt it was working on as soon as
/// it takes a later one, and a result returned before that is read without
/// the clips, which the model then sees only some requests later. Taking a
/// video takes an agent several seconds.
const steered_wait_ms = 45_000

/// How long an agent that steers may take to say whether words joined its
/// turn.
const steering_wait_ms = 5000

/// What an agent turn takes from whoever starts it.
pub type AgentTurn {
  AgentTurn(
    agent: Connection,
    /// The agent's own id for the conversation.
    conversation: String,
    /// What the conversation's MCP address names this turn by (`bridge`).
    token: String,
    /// The name the agent knows albedo's MCP server by.
    server: String,
    model: String,
    /// What the agent takes in a prompt beside text.
    takes: prompt.Takes,
    /// The most bytes of text the agent takes in one prompt, when it has a
    /// limit: a longer prompt is sent as several (`prompt.parts`).
    text_bytes: Option(Int),
    /// Whether the agent takes words into a running turn through
    /// `wire.steering_method`.
    steers: Bool,
    /// Whether the agent shows its model the pictures of an MCP result.
    /// `omp` does not, so a cell's pictures go to it as a prompt's.
    result_pictures: Bool,
    prompt: List(wire.Block),
    /// The turn's commit, publish, kernel and progress callbacks.
    tools: ToolStep,
    /// Called once, when the agent first reports on the conversation or
    /// answers a prompt: from then on it holds what the turn sent it.
    taken: fn() -> Nil,
    /// Records a prompt the agent answered as one provider request: when it
    /// was sent, when it was answered, and the usage the agent reported for
    /// it. Answers the request row's id.
    recorded: fn(Int, Int, wire.Usage) -> Option(Int),
    /// Told each time the agent reports what its conversation holds: the
    /// tokens in it, and the window they fill.
    context: fn(Int, Int) -> Nil,
    /// Told the conversation's options when the agent reports them.
    options: fn(List(wire.ConfigOption)) -> Nil,
    /// Told the id of an option the turn asked the agent to change without
    /// waiting for its answer (`reset`).
    doubted: fn(String) -> Nil,
    /// Decides a permission request: the id of the option to pick, or None
    /// to answer that the request was cancelled. `allow_once` is the only
    /// policy today.
    permit: fn(wire.Permission) -> Option(String),
    /// Reads the session's settings again at a request boundary: after a
    /// python result is stored, before the agent reads it.
    refresh: fn() -> Result(Boundary, String),
    /// Asks the `Stopping` hooks as the turn would end with the agent's
    /// reply, having held it this many times already. What they add is
    /// committed, and keeps the turn going as the agent's next prompt.
    stopping: fn(String, Int) -> Result(List(types.Input), String),
    /// Whether a cell ended the turn without a reply (`end_turn()`), asked
    /// once the cell's result is stored.
    quieted: fn() -> Bool,
    /// Whether it ended to wait for an answer, which output the agent has
    /// not read does not hold up (`turn.waiting`).
    waits: fn() -> Bool,
    /// Clears the quiet, when the turn goes on for words that ask for an
    /// answer or for output the agent has not read.
    unquiet: fn() -> Nil,
    /// Takes what joined the turn since its last step. Its argument is
    /// whether the rows that only ride along are taken too
    /// (`turn.rides`): they are, when a python result is there to carry
    /// them.
    drain_steering: fn(Bool) -> Result(turn.Joined, String),
  )
}

type Message {
  FromAgent(connection.Event)
  Answered(Result(decode.Dynamic, connection.Failure))
  /// A prompt a later one steered was answered.
  Superseded(connection.Reply, Result(decode.Dynamic, connection.Failure))
  Python(Call)
  Stop
}

/// A python call over MCP, and when it arrived on the monotonic clock.
type Call {
  Call(arguments: String, reply: Subject(bridge.Answer), asked_ms: Int)
}

/// A turn a cell ended, while the step's other cells may still come. Hold
/// one result back: an agent with every result asks its model to go on.
type Closing {
  Closing(until_ms: Int, held: Option(fn() -> Nil))
}

/// A tool call of the agent's own that has not finished.
type Running {
  Running(step: Int, name: String, title: Option(String), input: String)
}

type State {
  State(
    turn: AgentTurn,
    events: Subject(connection.Event),
    down: process.Monitor,
    calls: Subject(Call),
    /// The prompt whose answer ends the turn. A prompt sent while another
    /// runs steers it, and the earlier one then answers `end_turn` at once.
    latest: connection.Reply,
    /// Whether `latest` still waits for its answer.
    open: Bool,
    /// When `latest` was sent, on the clock request rows use.
    asked_ms: Int,
    /// How often a `Stopping` hook kept the turn going.
    held: Int,
    /// Earlier prompts not yet answered, each with when it was sent. Their
    /// answers end nothing, and are read for the usage they report.
    superseded: List(#(connection.Reply, Int)),
    /// Counts stored messages and tool calls, for their live ids.
    step: Int,
    text: String,
    thinking: String,
    running: Dict(String, Running),
    /// Python calls the agent announced that have not arrived over MCP.
    announced: Int,
    /// The ids of the agent's tool calls that are python calls of albedo's.
    served: List(String),
    /// The blocks `latest` was sent with.
    asking: List(wire.Block),
    /// Blocks of prompts the agent refused while it worked on an earlier
    /// one, oldest first. They are sent once that one is answered.
    held_back: List(wire.Block),
    /// Python calls that arrived over MCP ahead of their announcement.
    waiting: List(Call),
    /// When the last python result went out, on the monotonic clock.
    served_ms: Option(Int),
    /// Whether a cell of the current step left output the agent's model has
    /// not read (`result_view.unread`).
    unread: Bool,
    /// Set from the cell that ends the turn until the step's cells are done.
    closing: Option(Closing),
    /// Whether `turn.taken` was called.
    taken: Bool,
    /// Whether the turn was stopped while it waited outside the loop.
    halted: Bool,
    /// The tokens the agent last said its conversation holds, this turn.
    context: Option(Int),
    started_ms: Int,
  )
}

/// What a request boundary found: where a python result is stored, a model's
/// own loop would build its next request, and the session's settings are
/// read again.
pub type Boundary {
  /// Nothing the agent need hear.
  Steady
  /// The session's settings changed and the agent still runs its turns: the
  /// conversation's options to set, and what the session noted of it.
  Reset(options: List(#(String, String)), note: Option(String))
  /// The session's profile no longer names this agent.
  Gone
}

/// How a turn ended without failing.
pub type Ended {
  /// The agent finished it. `answer` is its last reply, for an input that
  /// asked for one outside the transcript: None when it said nothing, or a
  /// cell ended the turn without a reply.
  Finished(answer: Option(String))
  /// The session left the agent at a request boundary (`Gone`): the python
  /// result is stored and answered, the agent's prompt is cancelled, and
  /// whoever runs the session's turns now goes on from the transcript.
  Left
}

/// Runs the turn to its end.
pub fn run(turn: AgentTurn) -> Result(Ended, Failure) {
  let events = process.new_subject()
  let calls = process.new_subject()
  let driver = process.self()
  let down = process.monitor(connection.pid(turn.agent))
  connection.listen(turn.agent, events)
  bridge.serve(turn.token, fn(arguments) { ask(driver, calls, arguments) })
  let _started = turn.tools.publish(view.ProviderStarted)
  let #(first, rest) = case prompt.parts(turn.prompt, turn.text_bytes) {
    [first, ..rest] -> #(first, rest)
    [] -> #([], [])
  }
  let state =
    State(
      turn:,
      events:,
      down:,
      calls:,
      latest: send(turn, first),
      open: True,
      asked_ms: albedo_clock.system_ms(),
      held: 0,
      superseded: [],
      step: 0,
      text: "",
      thinking: "",
      running: dict.new(),
      announced: 0,
      served: [],
      asking: first,
      held_back: [],
      waiting: [],
      served_ms: None,
      unread: False,
      closing: None,
      taken: False,
      halted: False,
      context: None,
      started_ms: albedo_clock.monotonic_ms(),
    )
  let outcome =
    loop(
      list.fold(rest, state, fn(state, part) { steered_by(sent(state, part)) }),
    )
  process.demonitor_process(down)
  bridge.retire(turn.token)
  outcome
}

fn send(turn: AgentTurn, blocks: List(wire.Block)) -> connection.Reply {
  connection.call(
    turn.agent,
    wire.prompt_method,
    wire.prompt(turn.conversation, blocks),
  )
}

/// A python call from the MCP route, answered by the turn's own process so
/// its rows land in order with what the agent streamed before it.
fn ask(
  driver: process.Pid,
  calls: Subject(Call),
  arguments: String,
) -> bridge.Answer {
  let reply = process.new_subject()
  let gone = process.monitor(driver)
  process.send(calls, Call(arguments, reply, albedo_clock.monotonic_ms()))
  let selector =
    process.new_selector()
    |> process.select(reply)
    |> process.select_specific_monitor(gone, fn(_) { bridge.NoTurn })
  let answer =
    process.selector_receive(selector, python_wait_ms)
    |> result.unwrap(bridge.Failed("the python call outlived its turn"))
  process.demonitor_process(gone)
  answer
}

type Next {
  Continue(State)
  Done(Ended)
}

fn loop(state: State) -> Result(Ended, Failure) {
  case next(state) {
    Ok(Continue(state)) -> loop(state)
    Ok(Done(ended)) -> Ok(ended)
    Error(failure) -> Error(failure)
  }
}

fn next(state: State) -> Result(Next, Failure) {
  use <- bool.lazy_guard(state.halted, fn() {
    stop(State(..state, halted: False))
  })
  let selector =
    process.new_selector()
    |> process.select_map(state.events, FromAgent)
    |> process.select_specific_monitor(state.down, fn(_) {
      FromAgent(connection.Ended("the agent disconnected"))
    })
    |> process.select_map(state.latest, Answered)
    |> process.select_map(state.calls, Python)
    |> turn.select_stop(Stop)
  let selector =
    list.fold(state.superseded, selector, fn(selector, earlier) {
      process.select_map(selector, earlier.0, Superseded(earlier.0, _))
    })
  let received = case state.waiting, state.closing {
    [], None -> Ok(process.selector_receive_forever(selector))
    [], Some(closing) ->
      process.selector_receive(
        selector,
        int.max(0, closing.until_ms - albedo_clock.monotonic_ms()),
      )
    _, _ -> process.selector_receive(selector, announce_wait_ms)
  }
  case received, state.waiting {
    Ok(message), _ -> received_message(state, message)
    Error(Nil), [] -> close(state)
    Error(Nil), _ -> serve_waiting(state)
  }
}

/// No other cell of the step came in time, so the turn a cell ended ends. A
/// call the agent announced may wait for the ending cell's result: it is
/// given that first, and a little longer.
fn close(state: State) -> Result(Next, Failure) {
  case state.closing, state.announced > 0 {
    Some(Closing(held: Some(_), ..)), True ->
      Ok(Continue(closing_until(released(state), sibling_wait_ms)))
    Some(Closing(held: Some(_), ..)), False -> {
      // What arrived while the result was held was said before it.
      use state <- result.try(flush(
        state,
        session_info.Tool,
        Some("commentary"),
        None,
      ))
      quit(released(state))
    }
    _, _ -> quit(state)
  }
}

/// Ends the turn a cell ended, unless a `Stopping` hook holds it.
fn quit(state: State) -> Result(Next, Failure) {
  let state = State(..state, closing: None)
  use <- held(state, "")
  cancel(state)
  Finished(None)
}

fn closing_until(state: State, wait_ms: Int) -> State {
  let held = option.then(state.closing, fn(closing) { closing.held })
  let until_ms = albedo_clock.monotonic_ms() + wait_ms
  State(..state, closing: Some(Closing(until_ms, held)))
}

/// `state` after giving the agent any result held back.
fn released(state: State) -> State {
  case state.closing {
    Some(Closing(until_ms, Some(answer))) -> {
      answer()
      State(..state, closing: Some(Closing(until_ms, None)))
    }
    _ -> state
  }
}

/// `state` once a turn that a cell ended goes on after all.
fn reopened(state: State) -> State {
  use <- bool.guard(state.closing == None, state)
  let state = released(state)
  state.turn.unquiet()
  State(..state, closing: None)
}

fn received_message(state: State, message: Message) -> Result(Next, Failure) {
  case message {
    // An agent holds other conversations too, and reports on each.
    FromAgent(connection.Notified(method, params)) ->
      case method == wire.update_method, decode.run(params, wire.update()) {
        True, Ok(#(conversation, update))
          if conversation == state.turn.conversation
        -> updated(took(state), update)
        _, _ -> Ok(Continue(state))
      }
    FromAgent(connection.Requested(id, method, params)) -> {
      case
        method == wire.permission_method,
        decode.run(params, wire.permission())
      {
        True, Ok(permission) -> permit(state, id, permission)
        _, _ ->
          connection.refuse(
            state.turn.agent,
            id,
            -32_601,
            "albedo does not serve " <> method,
          )
      }
      Ok(Continue(state))
    }
    FromAgent(connection.Ended(why)) -> {
      use _ <- result.try(flush(state, session_info.Interrupted, None, None))
      Error(RunFailed(why))
    }
    Answered(outcome) -> answered(state, outcome)
    Superseded(reply, outcome) ->
      Ok(Continue(superseded(state, reply, outcome)))
    Python(call) -> called(state, call)
    Stop -> stop(state)
  }
}

/// A python call arrived over MCP: it is served once the agent has
/// announced it, so what the agent said first is stored first.
fn called(state: State, call: Call) -> Result(Next, Failure) {
  use <- bool.lazy_guard(state.announced > 0, fn() {
    serve(State(..state, announced: state.announced - 1), call)
  })
  Ok(Continue(State(..state, waiting: list.append(state.waiting, [call]))))
}

/// An earlier prompt was answered: the usage it reports is one request
/// more, and it waits no longer.
fn superseded(
  state: State,
  reply: connection.Reply,
  outcome: Result(decode.Dynamic, connection.Failure),
) -> State {
  let #(answered, waiting) =
    list.partition(state.superseded, fn(earlier) { earlier.0 == reply })
  case answered, outcome |> result.map(decode.run(_, wire.stopped())) {
    [#(_, asked_ms)], Ok(Ok(wire.Stopped(_, Some(used)))) -> {
      let _row = record(state, asked_ms, used)
      Nil
    }
    _, _ -> Nil
  }
  State(..state, superseded: waiting)
}

/// Serves the oldest python call that waits for its announcement.
fn serve_waiting(state: State) -> Result(Next, Failure) {
  case state.waiting {
    [] -> Ok(Continue(state))
    [call, ..waiting] -> serve(State(..state, waiting:), call)
  }
}

fn serve(state: State, call: Call) -> Result(Next, Failure) {
  let before = state.turn.quieted()
  let ran = {
    use #(state, served, unread) <- result.try(python(state, call.arguments))
    // What joined the turn while the call ran is read with its result, as a
    // model's next request carries both. Only words that ask for an answer
    // are a prompt of their own.
    use #(_, joined) <- result.try(
      state.turn.drain_steering(True) |> result.map_error(RunFailed),
    )
    use boundary <- result.map(
      state.turn.refresh() |> result.map_error(RunFailed),
    )
    #(state, served, unread, joined, boundary)
  }
  // A turn that ends here, as one stopped while its cell ran, leaves the
  // agent waiting for the call's result and then working on: it is told
  // to stop.
  use #(state, served, unread, joined, boundary) <- result.try(
    result.map_error(ran, fn(failure) {
      cancel(state)
      failure
    }),
  )
  let #(riding, asking) = list.partition(joined, fn(row) { row.1 })
  let notes =
    list.filter_map(riding, fn(row) {
      case row.0.input {
        types.User(text) | types.UserImage(text, _) -> Ok(text)
        _ -> Error(Nil)
      }
    })
  let noted = case boundary {
    Reset(options, note) -> {
      list.each(options, reset(state, _))
      option.values([note])
    }
    Steady | Gone -> []
  }
  let asking = list.map(asking, fn(row) { row.0.input })
  let quiet = state.turn.quieted()
  // `end_turn()` already checked the cell that called it.
  let #(state, quiet) =
    weighed(state, call, quiet, unread && { before || !quiet })
  // A clip goes to the agent as a prompt, ahead of the result: sent while
  // the call is still open it steers the agent, whose model then reads the
  // result and the clip together. So does a picture, for an agent that
  // shows its model none of an MCP result's.
  let #(apart, pictures) =
    prompt.apart(served.images, state.turn.result_pictures)
  let state = case boundary, quiet, asking {
    Gone, _, _ | _, True, [] -> state
    _, _, _ ->
      case prompt.attached(apart, state.turn.takes) {
        [] -> state
        blocks -> prompted(state, blocks) |> steered_by
      }
  }
  let answer = fn() {
    process.send(
      call.reply,
      bridge.Answered(bridge.Served(
        list.flatten([[served.text], notes, noted])
          |> list.filter(fn(text) { text != "" })
          |> string.join("\n\n"),
        pictures,
      )),
    )
  }
  State(..state, served_ms: Some(albedo_clock.monotonic_ms()))
  |> cell_done(boundary, quiet, asking, answer)
}

/// Whether the turn still ends after `call`, which left output to read when
/// `unread`: the agent reads output of the step's other cells first.
fn weighed(
  state: State,
  call: Call,
  quiet: Bool,
  unread: Bool,
) -> #(State, Bool) {
  let unread = unread || { state.unread && same_step(state, call) }
  let state = State(..state, unread:)
  case quiet && unread && !state.turn.waits() {
    True -> {
      state.turn.unquiet()
      #(reopened(state), False)
    }
    False -> #(state, quiet)
  }
}

/// Gives the agent a cell's result with `answer`, now or once the step's
/// other cells are done, and goes on with the turn or ends it.
fn cell_done(
  state: State,
  boundary: Boundary,
  quiet: Bool,
  asking: List(types.Input),
  answer: fn() -> Nil,
) -> Result(Next, Failure) {
  case boundary, quiet, asking, state.closing {
    Gone, _, _, _ -> {
      let state = released(state)
      answer()
      cancel(state)
      Ok(Done(Left))
    }
    // A serial agent may already have the ending cell's result. Hold the
    // next silent result in its place until the driver cancels the prompt.
    _, True, [], None | _, True, [], Some(Closing(held: None, ..)) ->
      Ok(Continue(
        State(..state, closing: Some(Closing(0, Some(answer))))
        |> closing_until(settle_ms),
      ))
    _, True, [], Some(_) -> {
      answer()
      Ok(Continue(closing_until(state, settle_ms)))
    }
    _, True, _, _ -> {
      let state = reopened(state)
      answer()
      state.turn.unquiet()
      Ok(Continue(asked(state, asking)))
    }
    _, False, _, _ -> {
      answer()
      Ok(Continue(asked(state, asking)))
    }
  }
}

/// Whether `call` was made in the step of the call served before it: the
/// agent made it before its model could have read that one's result.
fn same_step(state: State, call: Call) -> Bool {
  case state.closing, state.served_ms {
    Some(_), _ -> True
    None, Some(served_ms) -> call.asked_ms < served_ms + step_gap_ms
    None, None -> False
  }
}

/// Asks the agent to set one option of the conversation while it waits on
/// a python result, so its next request is made under it. The answer is not
/// waited for: an agent that reads one message at a time takes the request
/// once its prompt ends. Whoever keeps the conversation's options is told
/// this one is in doubt, so the session's next turn sets it again.
fn reset(state: State, option: #(String, String)) -> Nil {
  let _answer =
    connection.call(
      state.turn.agent,
      wire.set_option_method,
      wire.set_option(state.turn.conversation, option.0, option.1),
    )
  state.turn.doubted(option.0)
}

/// Stops the agent as it reads a python result: a cell ended the turn, or
/// the session left the agent. Nothing it writes after is kept, and waiting
/// for the prompt's answer keeps a late report out of the session's next
/// turn.
fn cancel(state: State) -> Nil {
  connection.notify(
    state.turn.agent,
    wire.cancel_method,
    wire.cancel(state.turn.conversation),
  )
  case
    process.receive(state.latest, cancel_wait_ms)
    |> result.map(result.map(_, decode.run(_, wire.stopped())))
  {
    Ok(Ok(Ok(wire.Stopped(_, Some(used))))) -> {
      let _row = record(state, state.asked_ms, used)
      Nil
    }
    _ -> Nil
  }
}

fn updated(state: State, update: wire.Update) -> Result(Next, Failure) {
  let publish = state.turn.tools.publish
  let run_id = state.turn.tools.run_id
  case update {
    wire.MessageChunk(text) -> {
      let state = responding(state)
      case publish(view.Text(run_id, live_id(state) <> ":0:0", text)) {
        True -> Ok(Continue(State(..state, text: state.text <> text)))
        False -> stop(state)
      }
    }
    wire.ThoughtChunk(text) -> {
      let state = responding(state)
      let shown =
        publish(view.Thinking(run_id, live_id(state) <> ":thinking", text, None))
      case shown {
        True -> Ok(Continue(State(..state, thinking: state.thinking <> text)))
        False -> stop(state)
      }
    }
    wire.ToolCalled(call) | wire.ToolChanged(call) ->
      tool_reported(state, update, call)
    wire.ContextUsed(used, size) -> {
      state.turn.context(used, size)
      Ok(Continue(State(..state, context: Some(used))))
    }
    wire.OptionsChanged(options) -> {
      state.turn.options(options)
      Ok(Continue(state))
    }
    wire.Titled(_) | wire.Unread(_) -> Ok(Continue(state))
  }
}

/// The agent reported on a tool call: a python call of albedo's is counted
/// as announced, and any other call is the agent's own.
fn tool_reported(
  state: State,
  update: wire.Update,
  call: wire.ToolCall,
) -> Result(Next, Failure) {
  let mine = ours(state, call)
  let state = case mine && !list.contains(state.served, call.id) {
    True -> State(..state, served: [call.id, ..state.served])
    False -> state
  }
  case mine, update, state.waiting {
    True, wire.ToolCalled(_), [] ->
      Ok(Continue(State(..state, announced: state.announced + 1)))
    True, wire.ToolCalled(_), _ -> serve_waiting(state)
    // The agent failed a call it announced before the call reached
    // albedo, so no result of albedo's will show what happened.
    True, wire.ToolChanged(_), _
      if call.status == Some(wire.Failed) && state.announced > 0
    -> {
      agent_tool(State(..state, announced: state.announced - 1), call)
      |> result.map(Continue)
    }
    True, _, _ -> Ok(Continue(state))
    False, _, _ -> result.map(agent_tool(state, call), Continue)
  }
}

/// Says the agent took the turn's prompt, once.
fn took(state: State) -> State {
  use <- bool.guard(when: state.taken, return: state)
  state.turn.taken()
  State(..state, taken: True)
}

/// Tells the session the agent has begun answering, once.
fn responding(state: State) -> State {
  case state.step, state.text, state.thinking {
    0, "", "" -> {
      let _told = state.turn.tools.publish(view.Responding)
      state
    }
    _, _, _ -> state
  }
}

fn live_id(state: State) -> String {
  state.turn.tools.run_id <> ":" <> int.to_string(state.step)
}

/// Whether `call` is the agent's view of a python call albedo's MCP server
/// serves: the bridge stores that one, so the turn must not store it again.
/// A later update of a call often names nothing but its id, so a call seen
/// to be one stays one (`state.served`).
fn ours(state: State, call: wire.ToolCall) -> Bool {
  let server =
    option.to_result(call.input, Nil)
    |> result.try(fn(input) {
      json.parse(input, decode.at(["ServerName"], decode.string))
      |> result.replace_error(Nil)
    })
  let labelled =
    list.any(option.values([call.name, call.title]), fn(label) {
      wire.names_tool(label, state.turn.server, "python")
    })
  list.contains(state.served, call.id)
  || server == Ok(state.turn.server)
  || case dict.get(state.running, call.id) {
    Ok(_) -> False
    Error(Nil) ->
      labelled || call.name == Some("call_mcp_tool") && call.input == None
  }
}

/// A tool call of the agent's own: shown as running when it starts, stored
/// with its result when it ends.
fn agent_tool(state: State, call: wire.ToolCall) -> Result(State, Failure) {
  let tools = state.turn.tools
  use #(state, known) <- result.try(case dict.get(state.running, call.id) {
    Ok(known) -> Ok(#(state, known))
    Error(Nil) -> {
      use state <- result.map(flush(
        state,
        session_info.Tool,
        Some("commentary"),
        None,
      ))
      let name = option.unwrap(call.name, option.unwrap(call.kind, "tool"))
      let _shown = tools.progress_running(state.step, 1, 0, call.id, name)
      #(
        State(..state, step: state.step + 1),
        Running(state.step, name, call.title, option.unwrap(call.input, "{}")),
      )
    }
  })
  let step = known.step
  let running =
    Running(
      step,
      known.name,
      option.or(call.title, known.title),
      option.unwrap(call.input, known.input),
    )
  case call.status {
    Some(wire.Completed) | Some(wire.Failed) -> {
      let failed = call.status == Some(wire.Failed)
      let progress_id =
        tool_progress.progress_id(
          generation: tools.generation,
          run_id: tools.run_id,
          step: step,
          attempt: 1,
          output_index: 0,
        )
      tools.progress_finish(progress_id)
      let stored = types.ToolCall(call.id, running.name, running.input)
      let body = case call.output, call.text {
        Some(output), _ -> output
        None, text -> string.join(text, "\n")
      }
      use _ <- result.try(commit_call(state, stored))
      use committed <- result.try(commit(
        state,
        [types.ToolOutput(call.id, body, [])],
        session_info.Tool,
        Some(conversation.ToolIdentity(progress_id, running.title, failed)),
        conversation.no_follow,
      ))
      let position = case committed {
        [entry, ..] -> option.map(entry.source, fn(source) { source.seq })
        [] -> None
      }
      let _shown = case position {
        Some(position) ->
          tools.publish(view.Tool(stored, body, progress_id, position, failed))
        None -> True
      }
      steered(State(..state, running: dict.delete(state.running, call.id)))
    }
    _ ->
      Ok(State(..state, running: dict.insert(state.running, call.id, running)))
  }
}

// The seam for a permission system: when sessions get one, a policy that asks
// the person replaces this as `AgentTurn.permit`. It may block, since the
// agent waits on the answer.
/// Allows the call this once. An albedo session runs unattended, as its own
/// python tool does, so nothing asks the person yet.
pub fn allow_once(permission: wire.Permission) -> Option(String) {
  let once =
    list.find(permission.options, fn(option) { option.kind == "allow_once" })
  case once, permission.options {
    Ok(option), _ -> Some(option.id)
    Error(Nil), [first, ..] -> Some(first.id)
    Error(Nil), [] -> None
  }
}

fn permit(state: State, id: jsonrpc.Id, permission: wire.Permission) -> Nil {
  connection.answer(state.turn.agent, id, case state.turn.permit(permission) {
    Some(option) -> wire.selected(option)
    None -> wire.cancelled()
  })
}

/// Stores the call as the assistant row its result attaches to.
fn commit_call(state: State, call: types.ToolCall) -> Result(Nil, Failure) {
  use item <- result.try(
    types.replay_from_json(
      types.Responses,
      json.object([
        #("type", json.string("function_call")),
        #("call_id", json.string(call.id)),
        #("name", json.string(call.name)),
        #("arguments", json.string(call.arguments)),
        #("status", json.string("completed")),
      ]),
    )
    |> result.replace_error(RunFailed("could not store the agent's tool call")),
  )
  commit(
    state,
    [types.Replay(item)],
    session_info.Tool,
    None,
    conversation.no_follow,
  )
  |> result.replace(Nil)
}

fn commit(
  state: State,
  inputs: List(types.Input),
  stage: conversation.Stage,
  tool: Option(conversation.ToolIdentity),
  follow: conversation.Follow,
) -> Result(List(transcript.Entry), Failure) {
  state.turn.tools.commit(inputs, stage, None, tool, follow)
  |> result.map_error(RunFailed)
}

/// Stores what the agent streamed since the last stored row, if anything.
/// No provider signed it, so a native model later reads only its text.
fn flush(
  state: State,
  stage: conversation.Stage,
  phase: Option(String),
  used: Option(usage.Metadata),
) -> Result(State, Failure) {
  flush_answer(state, stage, phase, used, None)
}

/// `flush`, for text that answers a prompt recorded as request `row`.
fn flush_answer(
  state: State,
  stage: conversation.Stage,
  phase: Option(String),
  used: Option(usage.Metadata),
  row: Option(Int),
) -> Result(State, Failure) {
  case state.text, state.thinking {
    "", "" -> Ok(state)
    text, thinking -> {
      use item <- result.try(
        projection.unfinished_output(text, thinking)
        |> result.map_error(RunFailed),
      )
      use _ <- result.map(commit(
        state,
        [types.Replay(item)],
        stage,
        None,
        conversation.Follow(row, used, phase, [], []),
      ))
      State(..state, step: state.step + 1, text: "", thinking: "")
    }
  }
}

/// Runs a python call the agent made over MCP, through the path a model's
/// own call takes: hooks, the kernel, the stored result. Also answers whether
/// that left output to read.
fn python(
  state: State,
  arguments: String,
) -> Result(#(State, bridge.Served, Bool), Failure) {
  let tools = state.turn.tools
  use state <- result.try(flush(
    state,
    session_info.Tool,
    Some("commentary"),
    None,
  ))
  let call = types.ToolCall("call_" <> ids.random_hex(12), "python", arguments)
  use _ <- result.try(commit_call(state, call))
  let ran =
    tool_step.run(
      tools,
      tools.run_id,
      state.step,
      1,
      0,
      call,
      tools.images.clip_budget,
    )
  let state = State(..state, step: state.step + 1)
  case ran {
    Error(why) -> Error(RunFailed(why))
    Ok(#(entry, told, _cell)) -> {
      use _ <- result.try(case told {
        [] -> Ok(Nil)
        _ ->
          commit(
            state,
            list.map(told, fn(item) { item.0 }),
            session_info.Tool,
            None,
            conversation.Follow(
              ..conversation.no_follow,
              kinds: list.index_map(told, fn(item, offset) { #(offset, item.1) }),
            ),
          )
          |> result.replace(Nil)
      })
      let added =
        list.filter_map(told, fn(item) {
          case item.0 {
            types.User(text) -> Ok(text)
            _ -> Error(Nil)
          }
        })
      let served = case entry.input {
        types.ToolOutput(_, body, images) ->
          bridge.Served(string.join([body, ..added], "\n\n"), images)
        _ -> bridge.Served(string.join(added, "\n\n"), [])
      }
      Ok(#(state, served, result_view.unread(entry.input)))
    }
  }
}

/// Sends the agent what people and other sessions queued for this turn that
/// asks for an answer. What only rides along stays waiting: nothing here
/// carries it, and a prompt of its own would get an answer nobody asked for.
fn steered(state: State) -> Result(State, Failure) {
  use #(_, joined) <- result.map(
    state.turn.drain_steering(False) |> result.map_error(RunFailed),
  )
  case joined {
    [] -> state
    _ -> asked(reopened(state), list.map(joined, fn(row) { row.0.input }))
  }
}

/// `state` after sending `inputs` as a prompt, when they hold any. A prompt
/// sent mid-turn steers the agent, and it becomes the prompt whose answer
/// ends the turn.
fn asked(state: State, inputs: List(types.Input)) -> State {
  prompted(state, prompt.blocks(inputs, state.turn.takes))
}

/// `state` once the agent has answered the prompt its newest one steered, or
/// `steered_wait_ms` have passed.
fn steered_by(state: State) -> State {
  case state.superseded {
    [] -> state
    [#(earlier, _), ..] -> {
      let waited =
        process.new_selector()
        |> process.select_map(earlier, Superseded(earlier, _))
        |> turn.select_stop(Stop)
        |> process.selector_receive(steered_wait_ms)
      case waited {
        Ok(Superseded(reply, outcome)) -> superseded(state, reply, outcome)
        // The wait took the turn's stop, which the loop acts on next.
        Ok(Stop) -> State(..state, halted: True)
        _ -> state
      }
    }
  }
}

/// `state` after sending `blocks` as a prompt, when there are any. Blocks
/// with more text than the agent takes in one prompt go as several, each
/// after the first sent once the agent took the one before, so they are
/// read in order: an agent answers a prompt as soon as it takes a later one.
fn prompted(state: State, blocks: List(wire.Block)) -> State {
  case blocks, prompt.parts(blocks, state.turn.text_bytes) {
    [], _ | _, [] -> state
    _, [first, ..rest] ->
      case joined(state, blocks) {
        True -> state
        False ->
          list.fold(rest, sent(state, first), fn(state, part) {
            steered_by(sent(state, part))
          })
      }
  }
}

/// Whether the agent took `blocks` into the turn it is working on. One that
/// steers is asked to while a prompt is open: `omp` cancels that prompt, and
/// a tool call in flight, when it is sent another. The open prompt then
/// stays the one whose answer ends the turn. An agent that says no turn is
/// running, or does not answer in time, is sent a prompt.
fn joined(state: State, blocks: List(wire.Block)) -> Bool {
  use <- bool.guard(!state.open || !state.turn.steers, False)
  let answer =
    connection.call(
      state.turn.agent,
      wire.steering_method,
      wire.prompt(state.turn.conversation, blocks),
    )
    |> process.receive(steering_wait_ms)
  case answer {
    Ok(Ok(result)) -> decode.run(result, wire.joined()) == Ok(True)
    _ -> False
  }
}

/// `state` after sending `blocks` as one prompt.
fn sent(state: State, blocks: List(wire.Block)) -> State {
  State(
    ..state,
    latest: send(state.turn, blocks),
    asking: blocks,
    open: True,
    asked_ms: albedo_clock.system_ms(),
    // A prompt the agent already answered reports nothing more.
    superseded: case state.open {
      True -> [#(state.latest, state.asked_ms), ..state.superseded]
      False -> state.superseded
    },
  )
}

/// Records the prompt sent at `asked_ms` as a request answered now.
fn record(state: State, asked_ms: Int, used: wire.Usage) -> Option(Int) {
  state.turn.recorded(asked_ms, albedo_clock.system_ms(), used)
}

fn answered(
  state: State,
  outcome: Result(decode.Dynamic, connection.Failure),
) -> Result(Next, Failure) {
  let state = case outcome {
    Ok(_) -> took(reopened(state))
    Error(_) -> reopened(state)
  }
  case outcome |> result.map(decode.run(_, wire.stopped())) {
    Ok(Ok(wire.Stopped(wire.EndTurn, used))) ->
      finished(State(..state, open: False), used)
    Ok(Ok(wire.Stopped(stop_reason, used))) -> {
      let _row = option.then(used, record(state, state.asked_ms, _))
      use _ <- result.try(flush(state, session_info.Interrupted, None, None))
      Error(case stop_reason {
        wire.MaxTokens ->
          ModelStopped(
            types.LengthLimit,
            "the agent stopped at its output limit",
          )
        wire.Refusal ->
          ModelStopped(
            types.ContentFiltered(None, None),
            "the agent refused to go on",
          )
        wire.MaxTurnRequests ->
          RunFailed("the agent reached its limit of requests for one turn")
        wire.OtherStop(name) -> RunFailed("the agent stopped: " <> name)
        wire.Cancelled | wire.EndTurn -> RunFailed("cancelled")
      })
    }
    Ok(Error(_)) -> Error(RunFailed("the agent's answer could not be read"))
    Error(connection.Refused(rejection)) ->
      case state.superseded {
        // An agent that takes one prompt at a time, as Mistral Vibe does,
        // refuses one sent while it works. The earlier prompt is still the
        // turn's, and this one waits for its answer.
        [#(earlier, asked_ms), ..waiting] ->
          Ok(Continue(
            State(
              ..state,
              latest: earlier,
              asked_ms:,
              superseded: waiting,
              asking: [],
              held_back: list.append(state.held_back, state.asking),
            ),
          ))
        [] ->
          Error(RunFailed("the agent refused the prompt: " <> rejection.message))
      }
    Error(connection.Gone(why)) -> {
      use _ <- result.try(flush(state, session_info.Interrupted, None, None))
      Error(RunFailed(why))
    }
    Error(connection.TimedOut) -> Error(RunFailed("the agent went silent"))
  }
}

/// The agent ended its answer: it is stored with the prompt's usage, unless
/// it is the agent saying it could not run the turn. The turn ends there
/// unless something still asks for an answer: words that arrived as the
/// agent finished, or a `Stopping` hook.
fn finished(state: State, used: Option(wire.Usage)) -> Result(Next, Failure) {
  case wire.executor_error(state.text) {
    Some(failure) -> Error(RunFailed(failure))
    None -> {
      let reply = state.text
      use state <- result.try(flush_answer(
        state,
        session_info.Idle,
        Some("final"),
        option.map(used, fn(_) { metadata(state) }),
        option.then(used, record(state, state.asked_ms, _)),
      ))
      let state = case state.held_back {
        [] -> state
        blocks -> sent(State(..state, held_back: []), blocks)
      }
      use state <- result.try(steered(state))
      case state.open {
        True -> Ok(Continue(state))
        False -> held(state, reply, fn() { Finished(spoken(reply)) })
      }
    }
  }
}

/// `reply` as what a turn answers with, when it says anything.
fn spoken(reply: String) -> Option(String) {
  case string.trim(reply) {
    "" -> None
    _ -> Some(reply)
  }
}

/// Asks the `Stopping` hooks as the turn would end with `reply`. What they
/// add is the agent's next prompt; with nothing added the turn ends as
/// `otherwise` ends it.
fn held(
  state: State,
  reply: String,
  otherwise: fn() -> Ended,
) -> Result(Next, Failure) {
  use added <- result.try(
    state.turn.stopping(reply, state.held) |> result.map_error(RunFailed),
  )
  let asking = asked(State(..state, held: state.held + 1), added)
  case asking.latest == state.latest {
    True -> Ok(Done(otherwise()))
    False -> {
      state.turn.unquiet()
      Ok(Continue(asking))
    }
  }
}

/// The turn was stopped: the agent is told, what it streamed is kept, and
/// the turn ends without waiting long for the agent to agree.
fn stop(state: State) -> Result(Next, Failure) {
  connection.notify(
    state.turn.agent,
    wire.cancel_method,
    wire.cancel(state.turn.conversation),
  )
  let _confirmed = process.receive(state.latest, cancel_wait_ms)
  use _ <- result.try(flush(
    settled(state),
    session_info.Interrupted,
    None,
    None,
  ))
  Error(RunFailed("cancelled"))
}

/// `state` with the text the agent sent before it confirmed the cancel.
fn settled(state: State) -> State {
  case process.receive(state.events, 0) {
    Error(Nil) -> state
    Ok(connection.Notified(_, params)) ->
      case decode.run(params, wire.update()) {
        Ok(#(_, wire.MessageChunk(text))) ->
          settled(State(..state, text: state.text <> text))
        Ok(#(_, wire.ThoughtChunk(text))) ->
          settled(State(..state, thinking: state.thinking <> text))
        _ -> settled(state)
      }
    Ok(_) -> settled(state)
  }
}

/// What a client shows for the session after an answer: the size of the
/// conversation as the agent last reported it. The answer's own usage is
/// not that. An agent counts a prompt's tokens over every request it made
/// for it, so a prompt with many tool calls reports several times what the
/// conversation holds. Without a report there is no size to show.
fn metadata(state: State) -> usage.Metadata {
  let elapsed = Some(albedo_clock.monotonic_ms() - state.started_ms)
  case state.context {
    None ->
      usage.from_completion(
        state.turn.model,
        None,
        albedo_clock.system_ms(),
        None,
        elapsed,
        None,
      )
    Some(tokens) ->
      usage.Metadata(
        state.turn.model,
        albedo_clock.system_ms(),
        Some(usage.Tokens(tokens, 0, None, None, None, None, None)),
        None,
        elapsed,
        None,
        Some(size.total([size.Measured(tokens, size.ReportedUsage)])),
      )
  }
}
