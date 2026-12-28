//// The worker executes model/tool work; the session actor owns its protocol.

import albedo/agent/acp_client/keeper
import albedo/agent/model_loop/faults
import albedo/agent/model_loop/history_prefix
import albedo/agent/model_loop/loop
import albedo/agent/model_loop/repetition
import albedo/agent/model_loop/tool_step
import albedo/kernel/execution/result_view
import albedo/observation/context_snapshot
import albedo/observation/events
import albedo/records/history/conversation
import albedo/records/storage/requests
import albedo/records/turn
import albedo/runtime
import albedo/runtime/request/clip_cost
import albedo/session/history/session_history
import albedo/session/history/session_prompt
import albedo/session/history/session_provider
import albedo/session/routing/session_agent
import albedo/session/session_state
import albedo/session/work/session_submission
import albedo_bytes/ids
import albedo_clock
import albedo_model as types
import albedo_process
import albedo_process/actor_call.{CalleeDown, TimedOut}
import albedo_sdk/accounts
import albedo_sdk/compaction
import albedo_sdk/extension
import albedo_sdk/store
import albedo_sdk/transcript
import gleam/bool
import gleam/erlang/atom
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub type Messages(message) {
  Messages(
    publish: fn(String, events.Event, Subject(Bool)) -> message,
    tool_progress_delta: fn(
      String,
      Int,
      Int,
      Int,
      String,
      String,
      Subject(Bool),
    ) -> message,
    tool_progress_running: fn(
      String,
      Int,
      Int,
      Int,
      String,
      String,
      Subject(Bool),
    ) -> message,
    tool_progress_reset: fn(String, Int, Subject(Nil)) -> message,
    tool_progress_finish: fn(String, String, Subject(Nil)) -> message,
    commit: fn(
      String,
      List(types.Input),
      conversation.Stage,
      Option(Int),
      Option(conversation.ToolIdentity),
      conversation.Follow,
      Subject(Result(List(transcript.Entry), String)),
      Subject(Nil),
    ) -> message,
    salvage: fn(
      String,
      String,
      Subject(Result(List(transcript.Entry), String)),
      Subject(Nil),
    ) -> message,
    context: fn(String, context_snapshot.Snapshot, Bool, Subject(Nil)) ->
      message,
    drain: fn(String, Bool, Subject(Result(turn.Joined, String)), Subject(Nil)) ->
      message,
    pin: fn(String, Option(Int), Subject(Nil)) -> message,
    prefix: fn(String, Option(history_prefix.Prefix), Subject(Nil)) -> message,
    sent: fn(String, extension.SentCall, Subject(Nil)) -> message,
    shell_delivery: fn(String, List(String), Subject(Nil)) -> message,
    compacting: fn(String, compaction.ProgressUpdate, Subject(Nil)) -> message,
    finished: fn(String, Result(Option(String), loop.Failure)) -> message,
    collect: message,
    acquire: fn(String, Subject(Result(runtime.Session, String))) -> message,
    boundary: fn(String, Subject(Result(loop.Refresh, String))) -> message,
  )
}

/// General events tolerate a session stall while the run remains live. A
/// cancellation or dead owner refuses continuation; progress acknowledgments
/// use their stricter policy below.
pub fn publish_fn(
  owner: Subject(message),
  run_id: String,
  messages: Messages(message),
  stop: turn.Latch,
  waiting timeout: Int,
) -> fn(events.Event) -> Bool {
  fn(event) {
    case
      actor_call.try_call(owner, waiting: timeout, sending: messages.publish(
        run_id,
        event,
        _,
      ))
    {
      Ok(keep_going) -> keep_going
      Error(TimedOut) -> !turn.raised(stop)
      Error(CalleeDown) -> False
    }
  }
}

/// Progress acknowledgments confirm the actor applied the projection. Refuse
/// continuation on a missing acknowledgment so unresolved fragments cannot
/// accumulate and a tool cannot start before its running state is accepted.
pub fn tool_progress_delta_fn(
  owner: Subject(message),
  run_id: String,
  messages: Messages(message),
  stop: turn.Latch,
  waiting timeout: Int,
) -> fn(Int, Int, Int, String, String) -> Bool {
  fn(step, attempt, output_index, name, fragment) {
    progress_acknowledged(
      owner,
      stop,
      timeout,
      sending: messages.tool_progress_delta(
        run_id,
        step,
        attempt,
        output_index,
        name,
        fragment,
        _,
      ),
    )
  }
}

pub fn tool_progress_running_fn(
  owner: Subject(message),
  run_id: String,
  messages: Messages(message),
  stop: turn.Latch,
  waiting timeout: Int,
) -> fn(Int, Int, Int, String, String) -> Bool {
  fn(step, attempt, output_index, tool_call_id, name) {
    progress_acknowledged(
      owner,
      stop,
      timeout,
      sending: messages.tool_progress_running(
        run_id,
        step,
        attempt,
        output_index,
        tool_call_id,
        name,
        _,
      ),
    )
  }
}

fn progress_acknowledged(
  owner: Subject(message),
  stop: turn.Latch,
  timeout: Int,
  sending message: fn(Subject(Bool)) -> message,
) -> Bool {
  use <- bool.guard(when: turn.raised(stop), return: False)
  case actor_call.try_call(owner, waiting: timeout, sending: message) {
    Ok(keep_going) -> keep_going && !turn.raised(stop)
    Error(_) -> False
  }
}

fn tool_progress_reset_fn(
  owner: Subject(message),
  run_id: String,
  messages: Messages(message),
) -> fn(Int) -> Nil {
  fn(attempt) {
    report(owner, messages.tool_progress_reset(run_id, attempt, _))
  }
}

fn tool_progress_finish_fn(
  owner: Subject(message),
  run_id: String,
  messages: Messages(message),
) -> fn(String) -> Nil {
  fn(progress_id) {
    report(owner, messages.tool_progress_finish(run_id, progress_id, _))
  }
}

/// The calls whose replies the turn cannot go on without. None is retried: a
/// timed-out request may already be applied, and a second commit would write
/// its inputs twice. Either miss ends the turn with an error, as a stopped
/// worker does; after a stall the session still applies the pending request
/// once it catches up, then records the turn as interrupted.
fn confirm(
  owner: Subject(message),
  what: String,
  waiting timeout: Int,
  sending make_request: fn(Subject(Result(reply, String))) -> message,
) -> Result(reply, String) {
  case actor_call.try_call(owner, waiting: timeout, sending: make_request) {
    Ok(reply) -> reply
    Error(TimedOut) ->
      Error(what <> " unconfirmed after a session stall; it may still be saved")
    Error(CalleeDown) -> Error(what <> " unconfirmed: the session stopped")
  }
}

/// A call whose answer waits for a commit. The session acknowledges it at
/// once, so a stalled session still ends the turn after `timeout`; the answer
/// follows on its own subject once the store has committed, for as long as
/// the session and the store live, since a slow disk is not a stall.
fn confirm_committed(
  owner: Subject(message),
  ledger: store.Store,
  what: String,
  waiting timeout: Int,
  sending make_request: fn(Subject(Result(reply, String)), Subject(Nil)) ->
    message,
) -> Result(reply, String) {
  let answer = process.new_subject()
  case
    actor_call.try_call(owner, waiting: timeout, sending: make_request(
      answer,
      _,
    ))
  {
    Error(TimedOut) ->
      Error(what <> " unconfirmed after a session stall; it may still be saved")
    Error(CalleeDown) -> Error(what <> " unconfirmed: the session stopped")
    Ok(Nil) -> {
      use session <- result.try(
        process.subject_owner(owner)
        |> result.replace_error(what <> " unconfirmed: the session stopped"),
      )
      store.await_delivery(ledger, answer, session)
      |> result.replace_error(what <> " unconfirmed: the session stopped")
      |> result.flatten
    }
  }
}

/// The worker's commit answers the rows it wrote, each with its time and seq.
pub fn commit_fn(
  owner: Subject(message),
  ledger: store.Store,
  run_id: String,
  messages: Messages(message),
  waiting timeout: Int,
) -> fn(
  List(types.Input),
  conversation.Stage,
  Option(Int),
  Option(conversation.ToolIdentity),
  conversation.Follow,
) -> Result(List(transcript.Entry), String) {
  fn(inputs, stage, thought_ms, tool, follow) {
    confirm_committed(
      owner,
      ledger,
      "commit",
      waiting: timeout,
      sending: fn(answer, ack) {
        messages.commit(
          run_id,
          inputs,
          stage,
          thought_ms,
          tool,
          follow,
          answer,
          ack,
        )
      },
    )
  }
}

fn salvage_fn(
  owner: Subject(message),
  ledger: store.Store,
  run_id: String,
  messages: Messages(message),
  waiting timeout: Int,
) -> fn(String) -> Result(List(transcript.Entry), String) {
  fn(note) {
    confirm_committed(
      owner,
      ledger,
      "salvage",
      waiting: timeout,
      sending: fn(answer, ack) { messages.salvage(run_id, note, answer, ack) },
    )
  }
}

/// Takes what joins the turn at a step. Its argument is whether the step
/// takes the rows that only ride along too (`turn.rides`).
pub fn drain_fn(
  owner: Subject(message),
  ledger: store.Store,
  run_id: String,
  messages: Messages(message),
  waiting timeout: Int,
) -> fn(Bool) -> Result(turn.Joined, String) {
  fn(riders) {
    confirm_committed(
      owner,
      ledger,
      "steering",
      waiting: timeout,
      sending: fn(answer, ack) { messages.drain(run_id, riders, answer, ack) },
    )
  }
}

/// The session's kernel for the call about to run. The session answers once
/// one is live, booting or adopting one if it holds none, and refuses a run
/// that was cancelled meanwhile.
fn acquire_fn(
  owner: Subject(message),
  run_id: String,
  messages: Messages(message),
) -> fn() -> Result(runtime.Session, String) {
  fn() {
    confirm(owner, "python kernel", waiting: 185_000, sending: messages.acquire(
      run_id,
      _,
    ))
  }
}

/// Bookkeeping the turn can go on without: a stalled session actor must not
/// kill the turn over it; fire and forget after the bound.
fn report(owner: Subject(message), make: fn(Subject(Nil)) -> message) -> Nil {
  let _reported = actor_call.try_call(owner, waiting: 5000, sending: make)
  Nil
}

/// How often a waiting worker reads its latch anyway. A cancel wakes it at
/// once (`turn.select_stop`); this only bounds a wake that went missing.
const stop_poll_ms = 60_000

type ServedCall {
  ServedCall(account: Option(String), explanation: Option(String))
}

type StreamReply =
  #(Result(types.Turn, types.Error), ServedCall)

type StreamMessage {
  StreamReturned(StreamReply)
  StreamStopped
  StreamRestarted
}

type CallSlot

@external(erlang, "erlang", "make_ref")
fn call_slot() -> CallSlot

fn save_call(slot: CallSlot, call: ServedCall) -> Nil {
  accounts.served(slot, call)
}

fn read_call(slot: CallSlot, fallback: ServedCall) -> ServedCall {
  accounts.last_served(slot, fallback)
}

/// Runs the stream in a linked helper and returns its account and error metadata.
/// Subjects and monitors are created by the worker that receives them.
pub fn stoppable(
  upstream: extension.Upstream,
  owner: Subject(message),
  stop: turn.Latch,
) -> extension.Upstream {
  stoppable_with(upstream, owner, stop, True)
}

/// Stops on a real cancel only; a pending request restart leaves it running.
fn cancellable(
  upstream: extension.Upstream,
  owner: Subject(message),
  stop: turn.Latch,
) -> extension.Upstream {
  stoppable_with(upstream, owner, stop, False)
}

fn stoppable_with(
  upstream: extension.Upstream,
  owner: Subject(message),
  stop: turn.Latch,
  restart: Bool,
) -> extension.Upstream {
  let slot = call_slot()
  extension.Upstream(
    ..upstream,
    account: fn() {
      read_call(slot, ServedCall(upstream.account(), None)).account
    },
    explain: fn(_) { read_call(slot, ServedCall(None, None)).explanation },
    stream: fn(request, on_event) {
      run_stoppable_stream(
        upstream,
        owner,
        stop,
        slot,
        request,
        on_event,
        restart,
      )
    },
  )
}

fn run_stoppable_stream(
  upstream: extension.Upstream,
  owner: Subject(message),
  stop: turn.Latch,
  slot: CallSlot,
  request: types.Request,
  on_event: fn(types.Event) -> types.Control,
  restart: Bool,
) -> Result(types.Turn, types.Error) {
  save_call(slot, ServedCall(None, None))
  case process.subject_owner(owner), stream_interrupted(stop, restart) {
    Error(_), _ | _, True -> Error(types.Cancelled)
    Ok(owner_pid), False -> {
      let monitor = process.monitor(owner_pid)
      let answer = process.new_subject()
      let helper =
        process.spawn(fn() {
          albedo_process.limit_memory(memory_limit_words)
          let outcome = upstream.stream(request, on_event)
          let explanation = case outcome {
            Error(error) -> upstream.explain(error)
            Ok(_) -> None
          }
          process.send(answer, #(
            outcome,
            ServedCall(upstream.account(), explanation),
          ))
        })
      let selector =
        process.new_selector()
        |> process.select_map(answer, StreamReturned)
        |> process.select_specific_monitor(monitor, fn(_) { StreamStopped })
        |> turn.select_stop(StreamStopped)
        |> turn.select_restart(StreamRestarted)
      // The request is built; what building it left behind need not
      // stay on the worker's heap for the whole provider wait.
      let _collected = collect_garbage()
      let #(outcome, served) = await_stream(helper, selector, stop, restart)
      save_call(slot, served)
      process.demonitor_process(monitor)
      outcome
    }
  }
}

fn stream_interrupted(stop: turn.Latch, restart: Bool) -> Bool {
  turn.raised(stop) || { restart && turn.restart_pending(stop) }
}

fn await_stream(
  helper: process.Pid,
  selector: process.Selector(StreamMessage),
  stop: turn.Latch,
  restart: Bool,
) -> StreamReply {
  case stream_interrupted(stop, restart) {
    True -> abandon(helper)
    False ->
      case process.selector_receive(selector, stop_poll_ms) {
        Ok(StreamReturned(outcome)) -> outcome
        Ok(StreamStopped) -> abandon(helper)
        // a wake can arrive after the worker already used that restart.
        Ok(StreamRestarted) | Error(Nil) ->
          await_stream(helper, selector, stop, restart)
      }
  }
}

fn abandon(helper: process.Pid) -> StreamReply {
  // Unlink before killing so the helper's forced exit cannot kill its worker.
  albedo_process.unlink_and_kill(helper)
  #(Error(types.Cancelled), ServedCall(None, None))
}

@external(erlang, "erlang", "garbage_collect")
fn collect_garbage() -> Bool

/// Observe actual response starts, not preparation or a completed generation.
/// Each request is checked against the session's pending shell receipts, so
/// the closure captures only the store and the session's id.
fn delivery_client(
  client: extension.Upstream,
  ledger: store.Store,
  session: String,
  owner: Subject(message),
  run_id: String,
  messages: Messages(message),
) -> extension.Upstream {
  extension.Upstream(..client, stream: fn(request: types.Request, on_event) {
    let pending =
      conversation.pending_shell_receipts(ledger, session)
      |> result.unwrap([])
    let receipts =
      list.filter_map(pending, fn(receipt) {
        case list.contains(request.input, types.User(receipt.0)) {
          True -> Ok(receipt.1)
          False -> Error(Nil)
        }
      })
    client.stream(request, fn(event) {
      case event, receipts {
        types.Started(_), [_, ..] ->
          report(owner, messages.shell_delivery(run_id, receipts, _))
        _, _ -> Nil
      }
      on_event(event)
    })
  })
}

/// 2 GiB on a 64-bit VM. A collection can count both the old and new heaps.
const memory_limit_words = 268_435_456

fn spawn_worker(
  kind: atom.Atom,
  run_id: String,
  work: fn() -> Nil,
) -> process.Pid {
  process.spawn_unlinked(fn() {
    albedo_process.limit_memory(memory_limit_words)
    albedo_process.label(kind, run_id)
    work()
  })
}

/// Who runs a turn's work.
pub type Driver {
  /// Albedo's own model loop, through the session's provider.
  ModelLoop
  /// The external agent the session's profile names.
  Agent(session_provider.AgentChoice)
}

/// What a run's worker sends the model as history.
pub type History {
  /// Entries the session projected before starting it.
  Given(List(transcript.Entry))
  /// The transcript through the turn's opening commit, which the worker reads
  /// and projects itself once the session opens the turn.
  ThroughOpening
}

pub fn start(
  state: session_state.State(message),
  prepared: runtime.Prepared,
  client: extension.Upstream,
  history: History,
  work: turn.Work,
  driver: Driver,
  run_id: String,
  messages: Messages(message),
) -> session_state.State(message) {
  let state = case work {
    turn.Turn(..) ->
      session_submission.membership(state, run_id)
      |> session_prompt.release_expired_pin(runtime.tools(prepared))
    _ -> state
  }
  // A turn, a compaction and a branch summary reach the agent, which
  // writes the summaries of a session it runs. A background call does not.
  let #(state, agent) = case driver, work {
    Agent(choice), turn.Turn(..)
    | Agent(choice), turn.Compaction(..)
    | Agent(choice), turn.Summary(..)
    -> {
      let #(state, keeper) = session_agent.keeper(state)
      #(state, Some(#(choice, keeper)))
    }
    _, _ -> #(state, None)
  }
  let owner = state.self
  let ledger = runtime.ledger(state.host)
  let stop = turn.latch()
  let client = case work {
    turn.Turn(..) ->
      delivery_client(client, ledger, state.info.id, owner, run_id, messages)
    _ -> client
  }
  let cancel_client = cancellable(client, owner, stop)
  let client = case work {
    turn.Turn(..) -> stoppable(client, owner, stop)
    _ -> cancel_client
  }
  let protocol = state.info.protocol
  // The worker's closures must capture these fields, never `state`: a spawn
  // copies everything its closure references, and the session state carries
  // the loaded transcript.
  let worker =
    turn_loop(
      state,
      prepared,
      client,
      cancel_client,
      run_id,
      messages,
      stop,
      work,
    )
  let agent =
    option.map(agent, fn(agent) {
      agent_turn(
        state,
        worker,
        agent.0,
        agent.1,
        drain_fn(owner, ledger, run_id, messages, waiting: 10_000),
        fn(receipts) {
          report(owner, messages.shell_delivery(run_id, receipts, _))
        },
      )
    })
  let opening =
    Opening(protocol, state.held_prefix, fn(prefix) {
      report(owner, messages.prefix(run_id, prefix, _))
    })
  let pid =
    spawn_worker(atom.create("albedo_worker"), run_id, fn() {
      process.send(
        owner,
        messages.finished(
          run_id,
          execute_work(worker, work, history, stop, opening, agent),
        ),
      )
    })
  let run = turn.new_run(run_id, pid, process.monitor(pid), stop, work)
  // The worker holds or reads the history it runs on; the session's copy is
  // released until the next load, since every commit is durable first.
  process.send(owner, messages.collect)
  session_state.start_run(state, run)
}

fn turn_loop(
  state: session_state.State(message),
  prepared: runtime.Prepared,
  client: extension.Upstream,
  cancel_client: extension.Upstream,
  run_id: String,
  messages: Messages(message),
  stop: turn.Latch,
  work: turn.Work,
) -> loop.Loop {
  let exclusive = turn.exclusive(state.active_submissions)
  let isolated = turn.isolated_event(state.active_submissions) != None
  let restart = case work {
    turn.Turn(..) if !exclusive && !isolated -> Some(stop)
    _ -> None
  }
  let owner = state.self
  let ledger = runtime.ledger(state.host)
  loop.Loop(
    state.info.model,
    client.resolved_effort,
    state.host,
    prepared,
    acquire_fn(owner, run_id, messages),
    state.pin,
    client,
    publish_fn(owner, run_id, messages, stop, waiting: 30_000),
    state.generation,
    tool_progress_delta_fn(owner, run_id, messages, stop, waiting: 30_000),
    tool_progress_running_fn(owner, run_id, messages, stop, waiting: 30_000),
    tool_progress_reset_fn(owner, run_id, messages),
    tool_progress_finish_fn(owner, run_id, messages),
    commit_fn(owner, ledger, run_id, messages, waiting: 10_000),
    fn(provider, protocol, route, request, observation, compacted) {
      let snapshot =
        context_snapshot.from_request(
          Some(albedo_clock.system_ms()),
          provider,
          conversation.protocol(protocol),
          protocol,
          route,
          request,
          observation,
        )
      // Inspection and post-compaction cleanup must not kill the turn if
      // the session actor stalls; leave the message queued after the bound.
      report(owner, messages.context(run_id, snapshot, compacted, _))
    },
    // A model request carries every row that joined, each in its place.
    fn() {
      drain_fn(owner, ledger, run_id, messages, waiting: 10_000)(True)
      |> result.map(fn(joined) { list.map(joined.1, fn(row) { row.0 }) })
    },
    fn(head) { report(owner, messages.pin(run_id, head, _)) },
    fn(call) { report(owner, messages.sent(run_id, call, _)) },
    // Who this session's provider requests are recorded under.
    state.info.id,
    state.info.provider,
    run_id,
    // Saved usage may describe a request a compaction since replaced.
    None,
    fn(update) { report(owner, messages.compacting(run_id, update, _)) },
    False,
    None,
    0,
    salvage_fn(owner, ledger, run_id, messages, waiting: 10_000),
    0,
    faults.none,
    refresh_fn(owner, run_id, messages, stop),
    fn() { exclusive || turn.quieted(stop) },
    fn() { turn.quieted(stop) },
    fn() { turn.waiting(stop) },
    fn() { turn.unquiet(stop) },
    repetition.new(),
    isolated,
    False,
    restart,
    session_submission.human_prompt(state.active_submissions),
    result_view.fresh(),
    None,
    cancel_client,
  )
}

fn refresh_fn(
  owner: Subject(message),
  run_id: String,
  messages: Messages(message),
  stop: turn.Latch,
) -> fn() -> Result(loop.Refresh, String) {
  fn() {
    confirm(
      owner,
      "model request boundary",
      waiting: 30_000,
      sending: messages.boundary(run_id, _),
    )
    |> result.map(fn(refreshed) {
      case refreshed {
        loop.Switched(selected) ->
          loop.Switched(
            loop.Selection(
              ..selected,
              upstream: stoppable(selected.upstream, owner, stop),
              cancel_upstream: cancellable(selected.upstream, owner, stop),
            ),
          )
        _ -> refreshed
      }
    })
  }
}

/// What a worker reading its history through the opening commit reads it
/// under: the session's protocol, the prefix the session holds from an
/// earlier turn, and where to hold what a turn that read everything leaves.
type Opening {
  Opening(
    protocol: types.Protocol,
    held: Option(history_prefix.Prefix),
    hold: fn(Option(history_prefix.Prefix)) -> Nil,
  )
}

/// What an agent turn's worker runs on. Like `turn_loop`'s closures it
/// captures fields, never `state`.
fn agent_turn(
  state: session_state.State(message),
  worker: loop.Loop,
  choice: session_provider.AgentChoice,
  keeper: keeper.Keeper,
  drain: fn(Bool) -> Result(turn.Joined, String),
  delivered: fn(List(String)) -> Nil,
) -> session_agent.Turn {
  let ledger = runtime.ledger(state.host)
  let session = state.info.id
  session_agent.Turn(
    choice:,
    keeper:,
    home: state.home,
    session:,
    cwd: state.info.cwd,
    profile: state.info.provider,
    protocol: state.info.protocol,
    inputs: session_submission.inputs(state.active_submissions),
    external_answer: worker.external_answer,
    tools: tool_step.ToolStep(
      host: worker.host,
      prepared: worker.prepared,
      acquire: worker.acquire,
      // The agent reads a result's pictures itself, at any size. Its clips
      // are the types the profile's route says its model reads.
      images: types.ImageLimits(
        ..types.any_images,
        media: worker.upstream.images.media,
      ),
      generation: worker.generation,
      run_id: worker.run_id,
      progress_running: worker.progress_running,
      progress_finish: worker.progress_finish,
      commit: worker.commit,
      publish: worker.publish,
    ),
    refresh: worker.refresh,
    prompted: fn(text) {
      loop.prompt_hooks(worker, text)
      |> result.map(option.map(_, list.map(_, fn(entry) { entry.input })))
    },
    stopping: fn(reply, held) {
      loop.stop_hooks(loop.Loop(..worker, held:), reply)
      |> result.map(list.map(_, fn(entry: transcript.Entry) { entry.input }))
    },
    quieted: worker.quieted,
    waits: worker.waiting,
    unquiet: worker.unquiet,
    upstream: worker.upstream,
    compacting: worker.report_compacting,
    observed: fn(request, observation, compacted) {
      worker.record_context(
        worker.profile,
        worker.upstream.protocol,
        clip_cost.route(
          worker.upstream.endpoint,
          worker.model,
          worker.upstream.images,
        ),
        request,
        observation,
        compacted,
      )
    },
    drain_steering: drain,
    // A shell command's receipt is delivered once the agent is sent it, as
    // `delivery_client` settles it for a model request.
    sent: fn(inputs) {
      let receipts =
        conversation.pending_shell_receipts(ledger, session)
        |> result.unwrap([])
        |> list.filter_map(fn(receipt) {
          case list.contains(inputs, types.User(receipt.0)) {
            True -> Ok(receipt.1)
            False -> Error(Nil)
          }
        })
      case receipts {
        [] -> Nil
        _ -> delivered(receipts)
      }
    },
  )
}

fn execute_work(
  worker: loop.Loop,
  work: turn.Work,
  history: History,
  stop: turn.Latch,
  opening: Opening,
  agent: Option(session_agent.Turn),
) -> Result(Option(String), loop.Failure) {
  let given = case history {
    Given(inputs) -> inputs
    ThroughOpening -> []
  }
  case work {
    turn.Compaction(..) ->
      case agent {
        Some(agent) -> session_agent.compact(agent, given)
        None -> loop.compact(worker, given)
      }
      |> result.map_error(loop.RunFailed)
      |> result.replace(None)
    // The session opens the turn once its inputs are committed; the
    // history read then is at least that commit's.
    turn.Turn(..) ->
      case turn.await_open(stop), history, agent {
        Some(upper), _, Some(agent) -> agent_work(worker, agent, upper)
        Some(_), Given(inputs), None ->
          loop.run(worker, worker.run_id, inputs, 0)
        Some(upper), ThroughOpening, None -> {
          // Without a horizon the turn reads the whole history, as it would
          // anyway: a failed read of one costs only that.
          let cut =
            runtime.history_horizon(worker.host, worker.prepared)
            |> result.unwrap(None)
          use opened <- result.try(
            session_history.opening(
              runtime.ledger(worker.host),
              worker.session,
              worker.profile,
              opening.protocol,
              upper,
              cut,
              opening.held,
            )
            |> result.map_error(loop.RunFailed),
          )
          opening.hold(opened.prefix)
          // The decoded rows are garbage now; the request built next
          // need not stack on them.
          let _collected = collect_garbage()
          loop.run(
            loop.Loop(..worker, window: opened.window),
            worker.run_id,
            opened.entries,
            0,
          )
        }
        None, _, _ -> Error(loop.RunFailed("cancelled before the turn began"))
      }
    // A background call never starts here; start_background owns it.
    turn.Background(_) ->
      Error(loop.RunFailed("background calls run through start_background"))
    // The summary or its failure goes straight to its caller, so the
    // run itself always ends cleanly.
    turn.Summary(instructions, last, reply) -> {
      process.send(
        reply,
        summarize(worker, agent, given, instructions)
          |> result.map(fn(text) { #(text, last) }),
      )
      Ok(None)
    }
  }
}

/// The summary of `given`, newest first, which a rewind removes: written by
/// the session's agent when one runs its turns, else by its model.
fn summarize(
  worker: loop.Loop,
  agent: Option(session_agent.Turn),
  given: List(transcript.Entry),
  instructions: Option(String),
) -> Result(String, String) {
  case agent {
    Some(agent) -> session_agent.summarize(agent, given, instructions)
    None -> loop.summarize_branch(worker, given, instructions)
  }
}

/// A turn its session's agent runs. A switch that takes the session to a
/// profile the agent does not run hands the turn to the model loop, which
/// goes on from the transcript as it does after any switch.
fn agent_work(
  worker: loop.Loop,
  agent: session_agent.Turn,
  upper: Int,
) -> Result(Option(String), loop.Failure) {
  case session_agent.run(agent, upper) {
    Ok(session_agent.Done(answer)) -> Ok(answer)
    Ok(session_agent.Native(selected, step)) ->
      loop.run(
        loop.Loop(
          ..worker,
          model: selected.model,
          effort: selected.effort,
          profile: selected.profile,
          upstream: selected.upstream,
          reported: None,
          warned_small: False,
          unfolded: None,
          window: None,
        ),
        worker.run_id,
        selected.inputs,
        step,
      )
    Error(failure) -> Error(failure)
  }
}

/// One background call an extension asked for. It commits nothing and
/// publishes nothing, so its worker carries no history and answers only its
/// own outcome and usage, which the session passes on to `reply`, and when
/// it started; the session queues submissions behind it as it does for a
/// compaction run. The run never announces itself on the agents bus: an idle
/// session stays idle.
pub fn start_background(
  state: session_state.State(message),
  client: extension.Upstream,
  request: types.Request,
  prefix: requests.Prefix,
  reply: Subject(Result(compaction.Answer, String)),
  finished: fn(String, Int, Result(compaction.Answer, String)) -> message,
) -> session_state.State(message) {
  let run_id = ids.random_hex(16)
  let owner = state.self
  let stop = turn.latch()
  let client = stoppable(client, owner, stop)
  // The worker's closures must capture these fields, never `state`: the
  // session state carries the loaded transcript.
  let worker =
    loop.CallContext(
      runtime.ledger(state.host),
      client,
      state.info.id,
      state.info.provider,
      run_id,
      None,
    )
  let pid =
    spawn_worker(atom.create("albedo_background"), run_id, fn() {
      let started = albedo_clock.system_ms()
      let outcome = loop.auxiliary(worker, request, prefix, requests.Background)
      process.send(owner, finished(run_id, started, outcome))
    })
  session_state.start_run(
    state,
    turn.new_run(
      run_id,
      pid,
      process.monitor(pid),
      stop,
      turn.Background(reply),
    ),
  )
}

pub type Supervised(a) {
  Done(Result(a, String))
  Stopped
}

pub fn supervised(
  owner: process.Subject(message),
  deadline_ms: Int,
  run: fn(turn.Latch) -> Result(a, String),
  finished: fn(Supervised(a)) -> message,
) -> #(process.Pid, turn.Latch) {
  let stop = turn.latch()
  let worker =
    process.spawn_unlinked(fn() {
      case process.subject_owner(owner) {
        Error(Nil) -> process.send(owner, finished(Stopped))
        Ok(owner_pid) ->
          run_supervised(owner, owner_pid, deadline_ms, stop, run, finished)
      }
    })
  #(worker, stop)
}

fn run_supervised(
  owner: process.Subject(message),
  owner_pid: process.Pid,
  deadline_ms: Int,
  stop: turn.Latch,
  run: fn(turn.Latch) -> Result(a, String),
  finished: fn(Supervised(a)) -> message,
) -> Nil {
  let owner_monitor = process.monitor(owner_pid)
  let answer = process.new_subject()
  let helper =
    process.spawn_unlinked(fn() {
      albedo_process.limit_memory(memory_limit_words)
      let outcome = run(stop)
      process.send(answer, Done(outcome))
    })
  let helper_monitor = process.monitor(helper)
  let selector =
    process.new_selector()
    |> process.select(answer)
    |> turn.select_stop(Stopped)
    |> process.select_specific_monitor(owner_monitor, fn(_) { Stopped })
    |> process.select_specific_monitor(helper_monitor, fn(_) { Stopped })
  let received = case turn.raised(stop) {
    True -> Ok(Stopped)
    False -> process.selector_receive(selector, deadline_ms)
  }
  let outcome = case received {
    Ok(Done(outcome)) -> Done(outcome)
    _ -> {
      turn.cancel_call(helper, stop)
      case process.receive(answer, 2000) {
        Ok(Done(_)) -> Nil
        _ -> {
          albedo_process.unlink_and_kill(helper)
        }
      }
      Stopped
    }
  }
  process.demonitor_process(owner_monitor)
  process.demonitor_process(helper_monitor)
  process.send(owner, finished(outcome))
}
