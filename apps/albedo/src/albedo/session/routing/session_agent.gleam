//// Turns run by the external agent a session's profile names. The session
//// actor keeps one agent per session (`keeper`), started at its first agent
//// turn and ended with the session, or when its profile stops naming that
//// agent. The turn itself runs in the turn's worker: it readies the agent,
//// gives a new conversation what the session already holds, and hands the
//// prompt to `driver.run`.

import albedo/agent/acp_client/agent_file
import albedo/agent/acp_client/connection
import albedo/agent/acp_client/driver
import albedo/agent/acp_client/keeper.{type Keeper}
import albedo/agent/acp_client/offers
import albedo/agent/acp_client/options
import albedo/agent/acp_client/prompt
import albedo/agent/acp_client/sign_in
import albedo/agent/acp_client/wire
import albedo/agent/context/backoff
import albedo/agent/context/provider_request
import albedo/agent/model_loop/loop.{type Failure, RunFailed}
import albedo/agent/model_loop/model_request
import albedo/agent/model_loop/tool_step.{type ToolStep}
import albedo/kernel/execution/result_view
import albedo/observation/events as view
import albedo/records/history/conversation
import albedo/records/storage/requests
import albedo/records/storage/sessions/agent_conversations.{Context}
import albedo/records/storage/stream_trace
import albedo/records/turn
import albedo/runtime
import albedo/session/history/session_history
import albedo/session/history/session_provider.{type AgentChoice, AgentChoice}
import albedo/session/routing/agent_handoff
import albedo/session/session_state.{type State}
import albedo_clock
import albedo_env
import albedo_env/log
import albedo_model as types
import albedo_model/size
import albedo_sdk/compaction
import albedo_sdk/compaction/row
import albedo_sdk/context_block
import albedo_sdk/extension
import albedo_sdk/hook
import albedo_sdk/profiles
import albedo_sdk/store
import albedo_sdk/transcript
import gleam/bool
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// The session's keeper, started when it has none or the one it had died.
/// Call it from the session actor, which the keeper ends with.
pub fn keeper(state: State(message)) -> #(State(message), Keeper) {
  let kept = keeper.living(state.agent, process.self())
  #(session_state.State(..state, agent: Some(kept)), kept)
}

/// Ends the session's agent and forgets its conversation, for a session
/// whose profile changed: turns another profile ran are not in that
/// conversation, so coming back to the agent opens a new one from the
/// transcript.
pub fn release(state: State(message)) -> State(message) {
  case state.agent {
    // The keeper has its agent close the conversation before it ends.
    Some(held) -> {
      keeper.retire(held, runtime.ledger(state.host), state.info.id)
      keeper.close(held)
    }
    None -> Nil
  }
  case agent_conversations.forget(runtime.ledger(state.host), state.info.id) {
    Ok(Nil) -> Nil
    Error(why) ->
      log.warning(
        "session " <> state.info.id <> " kept its agent conversation: " <> why,
      )
  }
  session_state.State(..state, agent: None)
}

/// One agent turn, as its worker runs it.
pub type Turn {
  Turn(
    choice: AgentChoice,
    keeper: Keeper,
    /// The daemon's home, where generated agent definitions live.
    home: String,
    session: String,
    cwd: String,
    profile: String,
    protocol: types.Protocol,
    /// What opened the turn.
    inputs: List(types.Input),
    /// Whether the turn answers an input that came alone from outside the
    /// transcript, which is given the agent's last reply.
    external_answer: Bool,
    tools: ToolStep,
    /// Reads the session's settings again where a model's request would be
    /// built (`session_run`'s `refresh_fn`).
    refresh: fn() -> Result(loop.Refresh, String),
    /// Asks the `Prompted` hooks about the turn's newest message: what they
    /// add for the agent to read after it, or None when one blocked it
    /// (`loop.prompt_hooks`).
    prompted: fn(String) -> Result(Option(List(types.Input)), String),
    /// Asks the `Stopping` hooks as the agent ends an answer, having held
    /// the turn this many times: what they add (`loop.stop_hooks`).
    stopping: fn(String, Int) -> Result(List(types.Input), String),
    /// Whether a cell ended the turn without a reply, and how to clear that
    /// (`turn.quieted`, `turn.unquiet`), and whether it waits for an answer
    /// (`turn.waiting`).
    quieted: fn() -> Bool,
    waits: fn() -> Bool,
    unquiet: fn() -> Nil,
    /// Takes what joins the turn at a step: `session_run.drain_fn`.
    drain_steering: fn(Bool) -> Result(turn.Joined, String),
    /// Told what the agent was sent, as it is sent.
    sent: fn(List(types.Input)) -> Nil,
    /// The upstream of the agent's profile, which sends nothing: the route
    /// the history's sizes are estimated for.
    upstream: extension.Upstream,
    /// Told how a fold of the history goes, for whoever watches the turn.
    compacting: fn(compaction.ProgressUpdate) -> Nil,
    /// Records what the agent's conversation holds for the context
    /// inspector: the request albedo would hand a new conversation, what
    /// the strategy observed preparing it, and whether it just folded.
    observed: fn(types.Request, Option(compaction.Observation), Bool) -> Nil,
  )
}

/// How an agent's turn ended without failing.
pub type Ended {
  /// The agent finished it. `answer` is its last reply, when the turn
  /// answers an input from outside the transcript.
  Done(answer: Option(String))
  /// A model switch took the session to a profile this agent does not run.
  /// The model loop goes on from `selection`, at `step`: 0 before the turn
  /// asked its `Prompted` hooks, 1 after.
  Native(selection: loop.Selection, step: Int)
}

/// Runs the turn to its end in the calling worker. `upper` is the
/// transcript's newest seq right after the turn's opening commit.
pub fn run(turn: Turn, upper: Int) -> Result(Ended, Failure) {
  // The session's settings are read where a model's first request would be
  // built: a switch its parent queued applies before the agent hears of
  // the turn.
  use refreshed <- result.try(turn.refresh() |> result.map_error(RunFailed))
  case refreshed {
    loop.Switched(selection) if selection.profile != turn.profile ->
      Ok(Native(selection, 0))
    loop.Switched(selection) ->
      hooked(
        Turn(
          ..turn,
          choice: AgentChoice(
            ..turn.choice,
            model: selection.model,
            effort: selection.effort,
          ),
        ),
        upper,
      )
    loop.Unchanged | loop.Reloaded(_) -> hooked(turn, upper)
  }
}

fn hooked(turn: Turn, upper: Int) -> Result(Ended, Failure) {
  // The hooks hear the turn's newest message before the agent does. A
  // block ends the turn there, with the message kept in the transcript.
  use added <- result.try(case list.last(turn.inputs) {
    Ok(types.User(text)) | Ok(types.UserImage(text, _)) ->
      turn.prompted(text) |> result.map_error(RunFailed)
    _ -> Ok(Some([]))
  })
  case added {
    None -> Ok(Done(None))
    Some(added) -> converse(turn, upper, added)
  }
}

/// What a request boundary inside the turn found. A switch that leaves the
/// agent's profile is put on `left` for whoever goes on with the turn.
fn boundary(
  turn: Turn,
  left: Subject(loop.Selection),
) -> Result(driver.Boundary, String) {
  use refreshed <- result.map(turn.refresh())
  case refreshed {
    loop.Switched(selection) if selection.profile == turn.profile ->
      driver.Reset([#("model", selection.model)], case selection.inputs {
        [transcript.Entry(input: types.User(note), ..), ..] -> Some(note)
        _ -> None
      })
    loop.Switched(selection) -> {
      process.send(left, selection)
      driver.Gone
    }
    loop.Unchanged | loop.Reloaded(_) -> driver.Steady
  }
}

/// The turn, once its hooks let it start: `added` is what they gave the
/// agent to read after the turn's own rows.
fn converse(
  turn: Turn,
  upper: Int,
  added: List(types.Input),
) -> Result(Ended, Failure) {
  let prepared = turn.tools.prepared
  let instructions = runtime.instructions(prepared)
  let context =
    runtime.context(prepared)
    |> list.map(context_block.render)
    |> string.join("\n\n")
  use #(arguments, system) <- result.try(
    launch(turn, instructions, context) |> result.map_error(RunFailed),
  )
  let spec = spec(turn, arguments, system)
  use opened <- result.try(open(turn, spec))
  use read <- result.try(
    session_history.opening(
      runtime.ledger(turn.tools.host),
      turn.session,
      turn.profile,
      turn.protocol,
      upper,
      None,
      None,
    )
    |> result.map_error(RunFailed),
  )
  let before = without(read.entries, list.reverse(turn.inputs)) |> list.reverse
  let from = handoff(turn, spec, instructions, opened.about.pictures)
  use Handed(opened, earlier, shown) <- result.try(handed(from, opened, before))
  // The inspector reads what a new conversation would be handed.
  let shown = compaction.Prepared(..shown, rows: prompt.handed_rows(shown.rows))
  let own = list.append(turn.inputs, added)
  // A conversation that holds the session's turns was measured by its agent
  // when it last reported, which says more than a strategy's estimate.
  let begun = case opened.fresh, opened.context {
    False, Some(context) -> Some(sized(shown.observation, context))
    _, _ -> shown.observation
  }
  turn.observed(request(from, shown, own), begun, shown.compacted)
  // The request the inspector reads, as the agent's report sizes it: what
  // the conversation was handed, and the rows the turn has written since.
  let inspect = fn(context) {
    turn.observed(
      request(from, shown, list.append(own, written(turn, upper))),
      Some(sized(shown.observation, context)),
      False,
    )
  }
  let takes = prompt.takes(opened.about)
  case prompt.blocks(own, takes) {
    [] -> Error(RunFailed("the turn opened with nothing to send its agent"))
    said -> {
      turn.sent(turn.inputs)
      let left = process.new_subject()
      let reports = process.new_subject()
      let ended =
        driver.run(
          driver.AgentTurn(
            agent: opened.agent,
            conversation: opened.conversation,
            token: opened.token,
            server: agent_file.server,
            model: turn.choice.model,
            takes:,
            text_bytes: text_bytes(turn),
            steers: opened.about.steers,
            result_pictures: turn.choice.flavor != profiles.OhMyPi,
            prompt: prompt.led(opened.unsaid, earlier, said),
            tools: tool_step.ToolStep(
              ..turn.tools,
              images: types.ImageLimits(
                ..turn.tools.images,
                media: prompt.readable(turn.tools.images.media, takes),
              ),
            ),
            taken: fn() { keeper.told(turn.keeper) },
            recorded: from.recorded(requests.Turn),
            context: fn(used, size) {
              keeper.reported(turn.keeper, Context(used, size))
              process.send(reports, Context(used, size))
              inspect(Context(used, size))
            },
            options: keeper.noticed(turn.keeper, _),
            doubted: keeper.doubt(turn.keeper, _),
            permit: driver.allow_once,
            refresh: fn() { boundary(turn, left) },
            stopping: turn.stopping,
            quieted: turn.quieted,
            waits: turn.waits,
            unquiet: turn.unquiet,
            drain_steering: fn(riders) {
              use #(at, joined) <- result.map(turn.drain_steering(riders))
              turn.sent(list.map(joined, fn(row) { row.0.input }))
              #(at, joined)
            },
          ),
        )
      settle(turn)
      // The agent's last report is what its conversation holds now, with
      // the rows written after it. This also undoes what the answer's usage
      // did to the size: an agent counts a prompt's tokens over every request
      // it made for it, which is no one request's input.
      case newest(reports, None) {
        Some(context) -> inspect(context)
        None -> Nil
      }
      case ended, process.receive(left, 0) {
        Ok(driver.Finished(answer)), _ ->
          Ok(
            Done(case turn.external_answer {
              True -> answer
              False -> None
            }),
          )
        Ok(driver.Left), Ok(selection) -> Ok(Native(selection, 1))
        Ok(driver.Left), Error(Nil) ->
          Error(RunFailed("the session left its agent mid-turn"))
        Error(failure), _ -> Error(failure)
      }
    }
  }
}

/// What the session's agent is opened with for this run.
fn spec(turn: Turn, arguments: List(String), system: String) -> keeper.Spec {
  let choice = turn.choice
  keeper.Spec(
    ledger: runtime.ledger(turn.tools.host),
    session: turn.session,
    profile: turn.profile,
    launch: connection.Launch(
      choice.executable,
      arguments,
      choice.environment,
      turn.cwd,
    ),
    system:,
    wanted: options.wanted(
      choice.model,
      option.map(choice.effort, types.effort_name),
      choice.mode,
    ),
    offered: fn(reported) {
      case offers.record(turn.home, turn.profile, choice.command, reported) {
        Ok(Nil) -> Nil
        Error(why) ->
          log.warning(
            "what profile " <> turn.profile <> "'s agent offers: " <> why,
          )
      }
    },
    sign_in: sign_in.ThroughAgent(
      advice: sign_in.advice(choice.flavor),
      patience_ms: sign_in.patience_ms,
      waiting: fn() {
        let _told =
          turn.tools.publish(view.note(
            "agent",
            sign_in.waiting(choice.flavor)
              <> " Stopping the turn gives the sign-in up.",
          ))
        Nil
      },
    ),
  )
}

/// Folds the session's history now, as `/compact` asks, with the agent as
/// the summarizer. `history` is the transcript, newest first. A fold that
/// was saved retires the agent's conversation: the turns it holds are
/// folded, so the session's next turn opens a new one from what the fold
/// left. Nothing is sent as a turn.
pub fn compact(
  turn: Turn,
  history: List(transcript.Entry),
) -> Result(Nil, String) {
  use _ <- result.try(compaction.require(
    turn.tools.publish(view.Checkpoint),
    "cancelled",
  ))
  let instructions = runtime.instructions(turn.tools.prepared)
  let context =
    runtime.context(turn.tools.prepared)
    |> list.map(context_block.render)
    |> string.join("\n\n")
  use #(arguments, system) <- result.try(launch(turn, instructions, context))
  let spec = spec(turn, arguments, system)
  use opened <- result.try(
    open(turn, spec) |> result.map_error(loop.failure_message),
  )
  let from = handoff(turn, spec, instructions, opened.about.pictures)
  let entries = list.reverse(history)
  use shown <- result.try(agent_handoff.prepare(
    from.handoff,
    opened,
    entries,
    hook.Manual,
  ))
  // The projection keeps a verbatim tail, so everything before the shared
  // suffix is what the strategy's replacement stands in for.
  use original_rows <- result.try(row.history(entries))
  let replaced = compaction.replaced(original_rows, shown.rows)
  let suffix = list.length(original_rows) - replaced
  let shown_inputs = compaction.row_inputs(shown.rows)
  let _published = case shown.compacted || replaced > 0 {
    True ->
      turn.tools.publish(view.Compacted(
        shown.observation,
        replaced,
        model_request.display_text(list.take(
          shown_inputs,
          list.length(shown_inputs) - suffix,
        )),
      ))
    False ->
      turn.tools.publish(view.note(
        "daemon",
        "history already fits; nothing new to compact",
      ))
  }
  turn.observed(request(from, shown, []), shown.observation, shown.compacted)
  case shown.compacted && !opened.fresh {
    True -> keeper.retire(turn.keeper, spec.ledger, turn.session)
    False -> Nil
  }
  Ok(Nil)
}

/// The summary of the rows a rewind would remove, `history` newest first,
/// written by the session's agent. It is asked in a conversation of its own
/// (`agent_handoff.branch`), so the session's conversation never reads the
/// question, and the agent is started when none runs. `wish` is the user's
/// own wish for what the summary should keep.
pub fn summarize(
  turn: Turn,
  history: List(transcript.Entry),
  wish: Option(String),
) -> Result(String, String) {
  let instructions = runtime.instructions(turn.tools.prepared)
  let context =
    runtime.context(turn.tools.prepared)
    |> list.map(context_block.render)
    |> string.join("\n\n")
  use #(arguments, system) <- result.try(launch(turn, instructions, context))
  // Its rows are asked about as text, so nothing is rendered for it.
  let from = handoff(turn, spec(turn, arguments, system), instructions, False)
  agent_handoff.branch(
    from.handoff,
    request_inputs(list.reverse(history)),
    wish,
  )
}

/// Says how far the transcript went when the turn left the conversation:
/// the agent wrote or was sent every row the turn committed.
fn settle(turn: Turn) -> Nil {
  case
    conversation.committed_snapshot(
      runtime.ledger(turn.tools.host),
      turn.session,
    )
  {
    Ok(boundary) -> keeper.caught_up(turn.keeper, boundary.upper)
    Error(_) -> Nil
  }
}

/// The provider an agent's request rows name: what ran, in place of a
/// protocol and an endpoint.
fn provider(choice: AgentChoice) -> String {
  "acp:" <> choice.executable
}

/// Fill the request's usage from the ACP reply. The ledger keeps its zero
/// defaults. Coverage requires both input and output and counts only the
/// optional fields the agent supplied.
pub fn record_prompt(
  database: store.Store,
  call: requests.Call,
  used: wire.Usage,
) -> Result(Int, String) {
  let reported = wire.reported(used)
  let observed = case used.input, used.output {
    Some(_), Some(_) ->
      Some(
        types.Usage(
          ..reported,
          cached_input_tokens: used.cached_read,
          cache_creation_tokens: used.cached_write,
          reasoning_tokens: used.thought,
        ),
      )
    _, _ -> None
  }
  requests.record_with_observation(
    database,
    requests.Call(..call, usage: Some(reported)),
    observed,
  )
}

/// Records one prompt the agent answered as a provider request of the run,
/// with the tokens the agent reported and no price, since an agent names
/// none. Answers the row's id, or None when it could not be written.
fn recorded(
  turn: Turn,
  kind: requests.Kind,
  asked_ms: Int,
  answered_ms: Int,
  used: wire.Usage,
) -> Option(Int) {
  let recorded =
    record_prompt(
      runtime.ledger(turn.tools.host),
      requests.Call(
        session: turn.session,
        kind:,
        profile: turn.profile,
        provider: provider(turn.choice),
        account: None,
        model: turn.choice.model,
        effort: option.map(turn.choice.effort, types.effort_name),
        started_ms: asked_ms,
        finished_ms: answered_ms,
        outcome: requests.Completed,
        usage: None,
        // Albedo built no request, so nothing here matches one it builds.
        prefix: requests.direct_prefix("", [], []),
        cache_marks: [],
        run_id: turn.tools.run_id,
        input_chain: "",
        streamed: stream_trace.Streamed(None, 0, 0, 0),
        reported: stream_trace.unreported,
        max_output_tokens: None,
        output_room: None,
        kept: None,
      ),
      used,
    )
  case recorded {
    Ok(row) -> Some(row)
    Error(error) -> {
      log.warning(
        "agent request record failed for session "
        <> turn.session
        <> ": "
        <> error,
      )
      None
    }
  }
}

/// The agent's arguments and the system text its conversation is opened
/// with. An agent albedo knows reads albedo's instructions as its system
/// prompt from a file albedo writes for it (`agent_file`), and is left the
/// python tool alone: Antigravity from an agent definition named on its
/// command line, which leaves the session's context blocks to say, and
/// `omp` from a prompt file named there. Any other agent is told all of it
/// in its conversation.
fn launch(
  turn: Turn,
  instructions: String,
  context: String,
) -> Result(#(List(String), String), String) {
  let choice = turn.choice
  let told = fn() {
    [instructions, agent_file.tool_note(choice.flavor), context]
    |> list.filter(fn(part) { part != "" })
    |> string.join("\n\n")
  }
  let now = albedo_clock.system_ms() / 1000
  case choice.flavor {
    profiles.GenericAgent -> Ok(#(choice.arguments, told()))
    profiles.Antigravity -> {
      let definition = agent_file.definition(instructions)
      use home <- result.try(
        albedo_env.lookup("HOME")
        |> option.to_result(
          "HOME is not set, so Antigravity's agent manifest could not be found",
        ),
      )
      let directory = turn.home <> "/acp/agents"
      use _ <- result.map(agent_file.install(
        directory,
        home <> "/.gemini/config/agents.json",
        definition,
        now,
      ))
      let _removed = agent_file.sweep(directory, definition.name, now)
      #(list.append(choice.arguments, ["--agent", definition.name]), context)
    }
    profiles.OhMyPi -> {
      let directory = turn.home <> "/acp/omp"
      let made = agent_file.system_prompt(told())
      use file <- result.map(agent_file.keep(directory, made, ".md", now))
      let _removed = agent_file.sweep_files(directory, ".md", made.name, now)
      #(
        list.append(choice.arguments, ["--no-tools", "--system-prompt", file]),
        "",
      )
    }
  }
}

/// What a run needs to prepare the session's history for its agent, and the
/// recorder its requests are written with.
type From {
  From(
    turn: Turn,
    spec: keeper.Spec,
    handoff: agent_handoff.Handoff,
    recorded: fn(requests.Kind) -> fn(Int, Int, wire.Usage) -> Option(Int),
  )
}

/// The most bytes of text the session's agent takes in one prompt, when it
/// is one whose limit is known.
fn text_bytes(turn: Turn) -> Option(Int) {
  case turn.choice.flavor {
    profiles.Antigravity -> Some(prompt.antigravity_text_bytes)
    // `omp` took a prompt of 300,000 bytes whole.
    profiles.OhMyPi | profiles.GenericAgent -> None
  }
}

fn handoff(
  turn: Turn,
  spec: keeper.Spec,
  instructions: String,
  pictures: Bool,
) -> From {
  let recorded = fn(kind) {
    fn(asked_ms, answered_ms, used) {
      recorded(turn, kind, asked_ms, answered_ms, used)
    }
  }
  From(
    turn:,
    spec:,
    handoff: agent_handoff.Handoff(
      host: turn.tools.host,
      kernel: turn.tools.prepared,
      keeper: turn.keeper,
      spec:,
      session: turn.session,
      profile: turn.profile,
      model: turn.choice.model,
      // A strategy that renders part of the history as pictures is shown a
      // route that takes none when the agent takes none in a prompt.
      upstream: case pictures {
        True -> turn.upstream
        False ->
          extension.Upstream(
            ..turn.upstream,
            images: types.limit_pictures(turn.upstream.images, Some(0)),
          )
      },
      instructions:,
      text_bytes: text_bytes(turn),
      publish: turn.tools.publish,
      compacting: turn.compacting,
      recorded: recorded(requests.Summarizer),
    ),
    recorded:,
  )
}

/// Readies the session's agent, for a worker that may be stopped meanwhile.
fn open(turn: Turn, spec: keeper.Spec) -> Result(keeper.Opened, Failure) {
  case keeper.open(turn.keeper, spec) {
    Ok(opened) -> Ok(opened)
    Error(keeper.Stopped) -> Error(RunFailed("cancelled"))
    Error(keeper.Failed(why)) -> Error(RunFailed(why))
  }
}

/// The conversation a turn runs in, what goes ahead of the turn's own rows
/// there, and the session's history as its strategy shows it.
type Handed {
  Handed(
    opened: keeper.Opened,
    lead: List(wire.Block),
    shown: compaction.Prepared,
  )
}

/// Prepares the history before the turn, oldest first, as the session's
/// compaction strategy shows it, folding first when a fold is due. A
/// conversation that holds none of the session's turns is given that. One
/// that holds them goes on, with the rows written since it last read the
/// transcript, unless a fold was just saved: the turns it holds are folded
/// then, so it is retired and a new conversation is given what the fold
/// left. A fold that failed leaves the conversation in use, the person is
/// told, and it is tried again once the conversation has grown
/// (`backoff`).
fn handed(
  from: From,
  opened: keeper.Opened,
  before: List(transcript.Entry),
) -> Result(Handed, Failure) {
  let turn = from.turn
  use before_rows <- result.try(
    row.history(before) |> result.map_error(RunFailed),
  )
  let unfolded = compaction.Prepared(before_rows, None, False, 0)
  use <- bool.guard(before == [], Ok(Handed(opened, [], unfolded)))
  // A fold that failed is not tried again until the conversation has
  // grown: nothing else changed, and trying spends the agent's prompts.
  let weight = fn() {
    agent_handoff.weight(from.handoff, opened, before)
    |> result.map_error(RunFailed)
  }
  use waits <- result.try(case opened.unfolded {
    None -> Ok(False)
    Some(failed) ->
      weight() |> result.map(fn(weight) { !backoff.due(Some(failed), weight) })
  })
  use <- bool.lazy_guard(waits, fn() { kept(from, opened, before, unfolded) })
  let prepared =
    agent_handoff.prepare(from.handoff, opened, before, hook.Automatic)
  use _ <- result.try(case prepared, opened.unfolded {
    Ok(_), Some(_) -> Ok(keeper.unfolded(turn.keeper, None))
    Error(_), earlier ->
      weight()
      |> result.map(fn(weight) {
        keeper.unfolded(turn.keeper, Some(backoff.failed(earlier, weight)))
      })
    Ok(_), None -> Ok(Nil)
  })
  case prepared, opened.fresh {
    Ok(shown), True -> Ok(Handed(opened, earlier(shown, opened), shown))
    Ok(shown), False if shown.compacted -> {
      keeper.retire(turn.keeper, from.spec.ledger, turn.session)
      let _told =
        turn.tools.publish(view.note(
          "compaction",
          "the session's history was folded; its agent goes on in a new conversation that starts from the fold",
        ))
      use opened <- result.map(open(turn, from.spec))
      Handed(opened, earlier(shown, opened), shown)
    }
    Ok(shown), False -> Ok(Handed(opened, since(before, opened), shown))
    Error(why), _ -> {
      log.warning(
        "session "
        <> turn.session
        <> " kept its history unfolded for its agent: "
        <> why,
      )
      let _told =
        turn.tools.publish(view.note(
          "compaction",
          "the session's history was not compacted for its agent: "
            <> why
            <> ". It is tried again once the conversation has grown.",
        ))
      kept(from, opened, before, unfolded)
    }
  }
}

/// The conversation with the history as it stands, when no fold is tried
/// or one failed. One that holds the session's turns goes on with the rows
/// written since it last read the transcript. A new one still has to be
/// told the history: as the strategy's saved state shows it.
fn kept(
  from: From,
  opened: keeper.Opened,
  before: List(transcript.Entry),
  unfolded: compaction.Prepared,
) -> Result(Handed, Failure) {
  let turn = from.turn
  case opened.fresh {
    False -> Ok(Handed(opened, since(before, opened), unfolded))
    True ->
      runtime.project_view_scoped(
        turn.tools.host,
        turn.tools.prepared,
        turn.choice.model,
        provider_request.request_source(
          from.handoff.upstream,
          turn.choice.model,
        ),
        Some(from.handoff.upstream),
        from.handoff.instructions,
        before,
        None,
        None,
      )
      |> result.map(fn(shown) { Handed(opened, earlier(shown, opened), shown) })
      |> result.map_error(RunFailed)
  }
}

/// The session's earlier turns as its strategy shows them, for a
/// conversation that holds none of them.
fn earlier(
  shown: compaction.Prepared,
  opened: keeper.Opened,
) -> List(wire.Block) {
  prompt.handed_rows(shown.rows)
  |> list.map(row.entry)
  |> request_inputs
  |> prompt.history(prompt.takes(opened.about))
}

/// The rows written since the conversation last read the transcript.
/// Nothing for one saved before turns recorded how far they read.
fn since(
  before: List(transcript.Entry),
  opened: keeper.Opened,
) -> List(wire.Block) {
  case opened.through {
    None -> []
    Some(through) ->
      list.filter(before, fn(entry) {
        case entry.source {
          Some(transcript.SourceRef(seq:, ..)) -> seq > through
          None -> False
        }
      })
      |> request_inputs
      |> prompt.since(prompt.takes(opened.about))
  }
}

/// The request albedo would hand a new conversation now: the agent's
/// instructions, the python tool, the history as `shown`, and `own`, the
/// rows the run adds. It is what the context inspector reads.
fn request(
  from: From,
  shown: compaction.Prepared,
  own: List(types.Input),
) -> types.Request {
  let turn = from.turn
  provider_request.request_for(
    turn.choice.model,
    turn.choice.effort,
    runtime.tools(turn.tools.prepared),
    turn.upstream.images,
    provider_request.kernel_prompt(turn.tools.prepared),
    result_view.fresh(),
    list.append(
      compaction.row_entries(shown.rows),
      provider_request.stamped_entries(own, None),
    ),
  )
}

/// `observation` with the agent's own report as the conversation's size.
fn sized(
  observation: Option(compaction.Observation),
  context: agent_conversations.Context,
) -> compaction.Observation {
  let reported = size.total([size.Measured(context.used, size.ReportedUsage)])
  let size = Some(reported)
  case observation {
    Some(observation) -> compaction.Observation(..observation, size:)
    None ->
      compaction.Observation(
        strategy: "none",
        status: "not_needed",
        source: "the agent's report of its conversation",
        history_source: "the session's transcript; the agent keeps its own copy",
        trigger_tokens: None,
        input_limit_tokens: Some(context.size),
        size:,
        before_items: None,
        after_items: None,
      )
  }
}

/// The rows the turn has written since it opened at `upper`, as a request
/// carries them. Nothing when they cannot be read.
fn written(turn: Turn, upper: Int) -> List(types.Input) {
  let ledger = runtime.ledger(turn.tools.host)
  conversation.committed_snapshot(ledger, turn.session)
  |> result.try(fn(boundary) {
    conversation.load_entries_between(
      ledger,
      turn.session,
      upper,
      boundary.upper,
    )
  })
  |> result.map(request_inputs)
  |> result.unwrap([])
}

/// The last value waiting on `reports`.
fn newest(reports: Subject(a), seen: Option(a)) -> Option(a) {
  case process.receive(reports, 0) {
    Ok(report) -> newest(reports, Some(report))
    Error(Nil) -> seen
  }
}

/// `entries`, oldest first, as a request carries them.
fn request_inputs(entries: List(transcript.Entry)) -> List(types.Input) {
  result_view.request_entries(entries, result_view.fresh()).0
}

/// `newest_first` without the turn's own opening rows at its head.
fn without(
  newest_first: List(transcript.Entry),
  opening: List(types.Input),
) -> List(transcript.Entry) {
  case newest_first, opening {
    [row, ..rows], [opened, ..rest] ->
      case said(row.input) == said(opened) {
        True -> without(rows, rest)
        False -> newest_first
      }
    _, _ -> newest_first
  }
}

/// What a person's row says, which is what a stored row and the input it
/// was written from share: a stored picture reads its bytes elsewhere.
fn said(input: types.Input) -> Option(String) {
  case input {
    types.User(text) | types.UserImage(text, _) -> Some(text)
    types.Assistant(_) | types.ToolOutput(..) | types.Replay(_) -> None
  }
}
