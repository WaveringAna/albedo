//// Model → tools → model. The session owns cancellation and durable commits.

import albedo_env/log
import albedo_protect
import albedo_sdk/session_info

import albedo/context/preparation
import albedo/context/provider_request.{type Pin, type Prompt, Pinned, Unpinned}
import albedo/history/conversation
import albedo/kernel as python
import albedo/kernel/result_view as python_view
import albedo/model_loop/history_prefix
import albedo/model_loop/measured
import albedo/model_loop/model_request
import albedo/model_loop/repetition
import albedo/model_loop/runaway
import albedo/model_loop/tool_step.{type Told, type ToolStep, ToolStep}
import albedo/observation/events as view
import albedo/observation/metrics
import albedo/observation/stream_trace
import albedo/runtime
import albedo/runtime/clip_cost
import albedo/runtime/state as runtime_state
import albedo/session/turn
import albedo/storage/requests
import albedo/usage/cache_fade
import albedo/usage/usage
import albedo_clock
import albedo_model as types
import albedo_model/size
import albedo_sdk/cache_ttl
import albedo_sdk/compaction
import albedo_sdk/compaction/row
import albedo_sdk/extension
import albedo_sdk/hook
import albedo_sdk/message_content
import albedo_sdk/projection
import albedo_sdk/settings
import albedo_sdk/store
import albedo_sdk/transcript
import gleam/bool
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// A switch applied between requests, with history projected for its new provider.
pub type Selection {
  Selection(
    model: String,
    effort: Option(types.Effort),
    profile: String,
    upstream: extension.Upstream,
    inputs: List(transcript.Entry),
    cancel_upstream: extension.Upstream,
  )
}

pub type Refresh {
  Unchanged
  Switched(Selection)
  /// newest first, the same order as the turn's inputs.
  Reloaded(inputs: List(transcript.Entry))
}

pub type Loop {
  Loop(
    model: String,
    effort: Option(types.Effort),
    host: runtime.Runtime,
    /// The session's composition: instructions, tools, and hooks.
    prepared: runtime.Prepared,
    /// The session's kernel for one tool call, and the notice its arrival
    /// left for the model; the turn holds no kernel between calls.
    acquire: fn() -> Result(runtime.Session, String),
    pin: Pin,
    upstream: extension.Upstream,
    publish: fn(view.Event) -> Bool,
    generation: String,
    progress_delta: fn(Int, Int, Int, String, String) -> Bool,
    progress_running: fn(Int, Int, Int, String, String) -> Bool,
    progress_reset: fn(Int) -> Nil,
    progress_finish: fn(String) -> Nil,
    /// Commits inputs at a stage; a model response passes how long the
    /// model thought before it, and what its commit also saves. Answers the
    /// rows it wrote, each with its time and seq.
    commit: fn(
      List(types.Input),
      conversation.Stage,
      Option(Int),
      Option(conversation.ToolIdentity),
      conversation.Follow,
    ) -> Result(List(transcript.Entry), String),
    record_context: fn(
      String,
      types.Protocol,
      size.Route,
      types.Request,
      Option(compaction.Observation),
      Bool,
    ) -> Nil,
    drain_steering: fn() -> Result(List(transcript.Entry), String),
    /// Reports the pin's compaction baseline (`Some`) or that compaction
    /// replaced the history the pinned prompt was cached with (`None`).
    report_pin: fn(Option(Int)) -> Nil,
    /// Reports each successful turn call as it went out, for the session's
    /// extensions to hear.
    report_call: fn(extension.SentCall) -> Nil,
    /// The session whose provider requests are recorded.
    session: String,
    /// The saved profile those calls went through.
    profile: String,
    run_id: String,
    /// A measured baseline and how much history its count already covers.
    reported: Option(measured.ReportedUsage),
    /// Updates compaction progress until the prepared request clears it.
    report_compacting: fn(compaction.ProgressUpdate) -> Nil,
    /// Whether this run already told the session its window is too small
    /// for compaction to make room.
    warned_small: Bool,
    /// How often a `Stopping` hook already kept this turn going.
    held: Int,
    /// Commits what a failed provider attempt streamed, with this note to go
    /// on from it, and answers the rows it wrote: nothing when the attempt
    /// showed nothing.
    salvage: fn(String) -> Result(List(transcript.Entry), String),
    /// Attempts this step already spent on streams that broke after showing
    /// output; its next call counts its retries on from them.
    spent: Int,
    /// What this step's attempts already got wrong, including salvaged ones.
    faults: Faults,
    refresh: fn() -> Result(Refresh, String),
    /// Whether this step may finish without assistant text: an editor prompt,
    /// or a step the model ended quietly (`end_turn()`). Asked only when
    /// a step comes back empty.
    allow_empty_reply: fn() -> Bool,
    /// Whether `end_turn()` ended this step during its tool calls, so the loop
    /// checks steering and `Stopping` hooks before finishing or continuing.
    quieted: fn() -> Bool,
    /// Whether the step ended the turn to wait for an answer (`turn.waiting`).
    waiting: fn() -> Bool,
    /// Clears the quiet state when steering or a `Stopping` hook continues
    /// the turn onto the next step.
    unquiet: fn() -> Nil,
    /// Whether this turn's steps keep calling the same bindings with nearly
    /// the same code.
    repeats: repetition.Watch,
    /// Whether this run answers an isolated external input.
    external_answer: Bool,
    /// Whether the provider said a request of this turn did not fit; the turn
    /// compacts once for it without replaying the refused request, and a
    /// second refusal ends it.
    overflowed: Bool,
    restart: Option(turn.Latch),
    /// Original human text admitted for this turn.
    human_prompt: Option(String),
    /// Tool outputs this turn already rendered for a request; each step's
    /// request reuses them and renders only what the step added.
    rendered: python_view.Rendered,
    /// What stands in for the rows before the turn's cut, while its history
    /// leaves them out.
    window: Option(history_prefix.Window),
    /// The upstream for calls that must only stop on cancel, not a restart.
    cancel_upstream: extension.Upstream,
  )
}

/// Dependencies shared by turn, summarizer, and background provider calls.
pub type CallContext {
  CallContext(
    ledger: store.Store,
    upstream: extension.Upstream,
    session: String,
    profile: String,
    run_id: String,
    report_call: Option(fn(extension.SentCall) -> Nil),
  )
}

fn call_context(state: Loop, upstream: extension.Upstream) -> CallContext {
  CallContext(
    runtime.ledger(state.host),
    upstream,
    state.session,
    state.profile,
    state.run_id,
    Some(state.report_call),
  )
}

/// Why a run ended without finishing. `message` is what people read.
pub type Failure {
  /// The provider refused or failed the model call.
  ProviderFailed(error: types.Error, message: String)
  /// The model stopped for a reason other than finishing its answer.
  ModelStopped(finish: types.Finish, message: String)
  /// Anything else: storage, hooks, a tool, a cancelled turn.
  RunFailed(message: String)
}

pub fn failure_message(failure: Failure) -> String {
  case failure {
    ProviderFailed(_, message)
    | ModelStopped(_, message)
    | RunFailed(message) -> message
  }
}

/// A step whose failure is ours, not the provider's or the model's.
fn plain(outcome: Result(a, String)) -> Result(a, Failure) {
  result.map_error(outcome, RunFailed)
}

/// Why a turn ended without finishing, with what it said first. A turn
/// names no output limit of its own, so a `LengthLimit` says which one
/// `ceiling` gave `request` and where it came from.
pub fn stopped_message(
  finish: types.Finish,
  output: List(types.ReplayItem),
  ceiling: extension.OutputCeiling,
  request: types.Request,
  endpoint: String,
) -> String {
  model_request.stopped_message(finish, output, ceiling, request, endpoint)
}

pub fn run(
  state: Loop,
  id: String,
  inputs: List(transcript.Entry),
  step: Int,
) -> Result(Option(String), Failure) {
  use <- history_prefix.with_reads(state.window)
  run_step(state, id, inputs, step)
}

fn run_step(
  state: Loop,
  id: String,
  inputs: List(transcript.Entry),
  step: Int,
) -> Result(Option(String), Failure) {
  use _ <- result.try(plain(checkpoint(state)))
  use refreshed <- result.try(plain(state.refresh()))
  let #(state, inputs) = case refreshed {
    Unchanged -> #(state, inputs)
    Reloaded(entries) -> #(Loop(..state, reported: None, window: None), entries)
    Switched(selected) -> #(
      Loop(
        ..state,
        window: None,
        model: selected.model,
        effort: selected.effort,
        profile: selected.profile,
        upstream: selected.upstream,
        cancel_upstream: selected.cancel_upstream,
        reported: None,
        warned_small: False,
      ),
      selected.inputs,
    )
  }
  use prompted <- result.try(plain(prompted(state, inputs, step)))
  case prompted {
    None -> Ok(None)
    Some(inputs) -> {
      let state = case step {
        0 -> Loop(..state, reported: restored_usage(state, inputs))
        _ -> state
      }
      converse(state, id, inputs, step)
    }
  }
}

/// Reuse the last completed request's usage while this one still continues it.
/// This also works after a daemon restart.
fn restored_usage(
  state: Loop,
  inputs: List(transcript.Entry),
) -> Option(measured.ReportedUsage) {
  let restored = {
    use last <- result.try(
      requests.last_turn(runtime.ledger(state.host), state.session)
      |> result.replace_error(Nil),
    )
    use #(previous, _) <- result.try(option.to_result(last, Nil))
    use usage <- result.try(option.to_result(requests.row_usage(previous), Nil))
    use <- bool.guard(
      previous.model != state.model
        || previous.profile != state.profile
        || previous.effort != option.map(state.effort, types.effort_name)
        || previous.provider != provider(state.upstream),
      Error(Nil),
    )
    use #(request, prefix, projected) <- result.try(
      rebuilt(state, inputs) |> result.replace_error(Nil),
    )
    let before = requests.row_prefix(previous)
    use <- bool.guard(
      prefix.replaced != before.replaced
        || prefix.strategy != before.strategy
        || prefix.inputs < before.inputs,
      Error(Nil),
    )
    let appended = list.drop(request.input, before.inputs)
    let after_response =
      list.drop_while(appended, fn(input) {
        case input {
          types.Replay(_) -> True
          _ -> False
        }
      })
    // The completed response is already priced by its output usage. Without
    // its replay here, this is no longer a continuation of that request.
    use <- bool.guard(appended == after_response, Error(Nil))
    // What arrived after the response is not in the provider's numbers. The
    // strategy's projection of the history is what a later request is
    // measured against, so the carried inputs are counted in it.
    let history = compaction.row_inputs(projected.rows)
    use reported <- result.try(
      measured.of_reply(
        Some(usage),
        list.take(history, list.length(history) - list.length(after_response)),
      )
      |> option.to_result(Nil),
    )
    let sent = list.take(request.input, before.inputs)
    let as_sent =
      prefix.head_hash == before.head_hash
      && prefix.projection_hash == before.projection_hash
      && previous.input_chain
      == Some(requests.input_chain_from_head(prefix.head_hash, sent))
    use <- bool.guard(as_sent, Ok(reported))
    use <- bool.guard(
      !answered_at(inputs, list.length(appended), previous.seq),
      Error(Nil),
    )
    reworded(
      state,
      request,
      history,
      reported,
      prefix.head_hash == before.head_hash,
    )
  }
  option.from_result(restored)
}

/// Whether the oldest of the newest `count` entries is the transcript row at
/// `seq`. When that is a reply's row, the entries before it are the rows its
/// request carried: rows are only ever appended.
fn answered_at(
  inputs: List(transcript.Entry),
  count: Int,
  seq: Option(Int),
) -> Bool {
  case list.drop(inputs, count - 1) {
    [transcript.Entry(source: Some(source), ..), ..] -> Some(source.seq) == seq
    _ -> False
  }
}

/// `reported` for a request that carries the rows it measured in other words,
/// as a new build does when it words a fold differently. The rows are most of
/// the size, so their measurement is closer than an estimate of them all. A
/// prompt that changed is counted again whole. An estimate errs high, so one
/// below the measurement means the rows shrank, as when `/shake` drops media,
/// and it is used instead.
fn reworded(
  state: Loop,
  request: types.Request,
  history: List(types.Input),
  reported: measured.ReportedUsage,
  same_head: Bool,
) -> Result(measured.ReportedUsage, Nil) {
  let estimate = size.estimate_request(
    route(state),
    option.unwrap(request.instructions, ""),
    request.tools,
    _,
  )
  let reported = case same_head {
    True -> reported
    False -> measured.ReportedUsage(..reported, changed: Some(estimate([])))
  }
  let whole = fn() { estimate(history) }
  let kept =
    measured.request_size(
      None,
      Some(reported),
      history,
      size.estimate(route(state), _),
      whole,
    )
  case size.total_tokens(kept) < size.tokens(whole()) {
    True -> Ok(reported)
    False -> Error(Nil)
  }
}

/// Restore against one saved-state projection. A horizon strategy reads
/// only the length of the prefix, even if matching fills in its rows.
fn rebuilt(
  state: Loop,
  inputs: List(transcript.Entry),
) -> Result(#(types.Request, requests.Prefix, compaction.Prepared), String) {
  use projected <- result.try(runtime.project_view_scoped(
    state.host,
    state.prepared,
    state.model,
    provider_request.request_source(state.upstream, state.model),
    Some(state.upstream),
    provider_request.prompt_text(request_prompt(state)),
    list.reverse(inputs),
    None,
    None,
  ))
  use #(_, _, built) <- result.map(build_prepared(state, inputs, projected))
  #(built.request, built.prefix, projected)
}

fn converse(
  state: Loop,
  id: String,
  inputs: List(transcript.Entry),
  step: Int,
) -> Result(Option(String), Failure) {
  use #(state, inputs) <- result.try(plain(check_reads(state, inputs)))
  use prepared <- result.try(
    plain(prepare(state, list.reverse(inputs), hook.Automatic)),
  )
  respond(state, id, inputs, step, prepared)
}

/// A result after the cut rendered as a cell only because of a call before
/// it needs the whole prefix read in.
fn check_reads(
  state: Loop,
  inputs: List(transcript.Entry),
) -> Result(#(Loop, List(transcript.Entry)), String) {
  case state.window {
    None -> Ok(#(state, inputs))
    Some(window) -> {
      case
        history_prefix.reads_differently(window, history_prefix.tail(inputs))
      {
        Ok(_) -> Ok(#(state, inputs))
        Error(reason) -> {
          log.warning(
            "history prefix refused session="
            <> state.session
            <> " "
            <> history_prefix.refusal_message(window, reason),
          )
          read_whole(state, inputs)
        }
      }
    }
  }
}

/// Build from the same projection even when the rendered suffix requires
/// reading the whole prefix in.
fn build_prepared(
  state: Loop,
  inputs: List(transcript.Entry),
  prepared: compaction.Prepared,
) -> Result(#(Loop, List(transcript.Entry), provider_request.Built), String) {
  use history <- result.try(row.history(list.reverse(inputs)))
  let extent = provider_request.extent(history, prepared.rows, omitted(state))
  use <- bool.lazy_guard(when: reaches_cut(state, extent), return: fn() {
    use #(state, inputs) <- result.try(read_whole(state, inputs))
    build_prepared(state, inputs, prepared)
  })
  let built =
    provider_request.build(
      state.model,
      state.effort,
      state.prepared,
      state.upstream.images,
      provider_request.settled(state.pin, extent)
        |> provider_request.prompt_for(state.prepared),
      extent,
      prepared,
      state.rendered,
    )
  Ok(#(state, inputs, built))
}

/// Sends the request `prepared` makes of `inputs`, and goes on from its answer.
fn respond(
  state: Loop,
  id: String,
  inputs: List(transcript.Entry),
  step: Int,
  prepared: compaction.Prepared,
) -> Result(Option(String), Failure) {
  use #(state, inputs, built) <- result.try(
    plain(build_prepared(state, inputs, prepared)),
  )
  let provider_request.Built(
    request:,
    prefix: _,
    extent:,
    sent: history_entries,
    rendered:,
  ) = built
  let history = prepared.rows
  let state = settle_pin(state, extent)
  case state.pin {
    Unpinned -> state.report_pin(Some(extent.replaced))
    Pinned(..) -> Nil
  }
  let history_inputs = compaction.row_inputs(history)
  let state = warn_small(Loop(..state, rendered:), prepared.observation)
  state.record_context(
    state.profile,
    state.upstream.protocol,
    route(state),
    request,
    prepared.observation,
    prepared.compacted,
  )
  // The stream callbacks run in the stream's own process and are copied there
  // with everything they capture: they take these fields, not the loop state.
  let answer =
    turn_answer(
      state,
      step,
      extent,
      compaction.row_inputs(history),
      request.input,
      prepared.observation,
    )
  let first = answer(request)
  use <- overflowed(state, id, inputs, step, first)
  use called <- result.try(first)
  use answered <- go_on(state, id, inputs, step, called)
  // A turn that ends with neither a reply nor a call left the user nothing.
  // Sending the same request again buys another full reasoning pass that
  // likely ends the same way, so the one retry says what went wrong.
  use called <- result.try(retry_empty_turn(state, request, answered, answer))
  use Called(attempt, row, turn, sent) <- go_on(state, id, inputs, step, called)
  let completed_usage = completion_usage(state, sent, row, turn, request)
  let replay = list.map(turn.output, types.Replay)
  // The request row learns the seq of the row it produced, and the session
  // its usage, in the response's own commit.
  use replay_entries <- result.try(
    plain(state.commit(
      replay,
      case turn.tool_calls {
        [] -> session_info.Idle
        _ -> session_info.Tool
      },
      turn.thought_ms,
      None,
      conversation.Follow(
        row,
        Some(completed_usage),
        case turn.finish, turn.tool_calls {
          types.Complete, [] -> Some("final")
          types.Complete, _ | types.ToolCalls, _ -> Some("commentary")
          _, _ -> None
        },
        sent_rows(state, history_entries),
        [],
      ),
    )),
  )
  let speechless_turn =
    model_request.speechless(turn) && !state.allow_empty_reply()
  let state =
    Loop(
      ..state,
      spent: 0,
      faults: no_faults,
      reported: measured.of_reply(
        turn.usage,
        list.append(history_inputs, replay),
      ),
    )
  case turn.tool_calls {
    [] ->
      case turn.finish {
        types.Complete if speechless_turn ->
          Error(RunFailed(model_request.speechless_message(state.model)))
        types.Complete -> {
          use steering <- result.try(plain(state.drain_steering()))
          stop_or_continue(
            state,
            id,
            inputs,
            step,
            turn.output,
            [replay_entries, steering],
            steering,
          )
        }
        finish ->
          Error(ModelStopped(
            finish,
            stopped_message(
              finish,
              turn.output,
              state.upstream.output,
              sent.request,
              state.upstream.endpoint,
            ),
          ))
      }
    _ -> {
      run_tool_calls(
        state,
        id,
        inputs,
        step,
        turn,
        history_inputs,
        replay_entries,
        attempt,
      )
    }
  }
}

fn turn_answer(
  state: Loop,
  step: Int,
  extent: provider_request.Extent,
  history: List(types.Input),
  prepared_input: List(types.Input),
  observation: Option(compaction.Observation),
) -> fn(types.Request) -> Result(Attempt(Called), Failure) {
  let #(run_id, publish, progress_delta) = #(
    state.run_id,
    state.publish,
    state.progress_delta,
  )
  let message_id = run_id <> ":" <> int.to_string(step)
  let route = route(state)
  let reported = state.reported
  fn(request: types.Request) {
    let prompt_size =
      turn_prompt_size(
        route,
        reported,
        history,
        prepared_input,
        observation,
        request,
      )
    let prefix = provider_request.request_prefix(request, extent, observation)
    call(
      call_context(state, state.upstream),
      requests.Turn,
      request,
      Some(prompt_size),
      prefix,
      requests.input_chain_from_head(prefix.head_hash, request.input),
      thread_for(state, request, prefix),
      publish,
      fn(event) {
        case view.stream_event(run_id, message_id, event) {
          Some(serialized) ->
            case publish(serialized) {
              True -> types.Continue
              False -> types.Stop
            }
          None -> types.Continue
        }
      },
      fn(attempt, event) {
        case event {
          types.ArgumentsDelta(output_index, name, fragment) ->
            case progress_delta(step, attempt, output_index, name, fragment) {
              True -> types.Continue
              False -> types.Stop
            }
          _ -> types.Continue
        }
      },
      state.progress_reset,
      state.salvage,
      state.spent + 1,
      faults: state.faults,
      restart: state.restart,
    )
    |> result.map_error(fn(error) {
      ProviderFailed(
        error,
        model_request.describe(state.upstream, state.model, error),
      )
    })
  }
}

/// What a turn call asks of the provider's copy of the conversation, on a
/// route that keeps one.
fn thread_for(
  state: Loop,
  request: types.Request,
  prefix: requests.Prefix,
) -> Option(types.Thread) {
  use <- bool.guard(!state.upstream.keeps_threads, None)
  requests.thread(
    runtime.ledger(state.host),
    state.session,
    requests.Route(
      state.profile,
      provider(state.upstream),
      state.upstream.account(),
      request.model,
    ),
    prefix.head_hash,
    request.input,
  )
  |> Some
}

/// How requests reach `upstream`, as their rows name it.
fn provider(upstream: extension.Upstream) -> String {
  types.protocol_name(upstream.protocol) <> ":" <> upstream.endpoint
}

/// The prompt size for `output_room`: reuses the compaction observation's
/// counted or reported-plus-delta total when `request` matches the prepared
/// input, else computes it from `reported` plus any new inputs.
fn turn_prompt_size(
  route: size.Route,
  reported: Option(measured.ReportedUsage),
  history: List(types.Input),
  prepared_input: List(types.Input),
  observation: Option(compaction.Observation),
  request: types.Request,
) -> size.Total {
  case request.input == prepared_input, observation {
    True, Some(compaction.Observation(size: Some(total), ..)) -> total
    same, _ -> {
      let inputs = case same {
        True -> history
        False ->
          list.append(
            history,
            list.drop(request.input, list.length(prepared_input)),
          )
      }
      measured.request_size(
        None,
        reported,
        inputs,
        size.estimate(route, _),
        fn() {
          size.estimate_request(
            route,
            option.unwrap(request.instructions, ""),
            request.tools,
            request.input,
          )
        },
      )
    }
  }
}

fn completion_usage(
  state: Loop,
  sent: extension.SentCall,
  row: Option(Int),
  turn: types.Turn,
  request: types.Request,
) -> usage.Metadata {
  let cache = fading(state, sent)
  let cache_loss = case row {
    Some(id) ->
      requests.cache_loss(
        runtime.ledger(state.host),
        state.session,
        id,
        option.then(cache, cache_fade.whole_for_ms),
      )
    None -> None
  }
  // The successful attempt's span, as its request row records it. A clock
  // that steps back reads as zero.
  let completed_usage =
    usage.from_completion(
      state.model,
      turn.usage,
      usage.now(),
      cache,
      Some(int.max(0, sent.finished_ms - sent.started_ms)),
      cache_loss,
    )
  // Each report teaches the route's estimate how the provider counts.
  case turn.usage {
    Some(reported_usage) ->
      size.observe(route(state), reported_usage.input_tokens, request)
    None -> Nil
  }
  completed_usage
}

fn run_tool_calls(
  state: Loop,
  id: String,
  inputs: List(transcript.Entry),
  step: Int,
  turn: types.Turn,
  history: List(types.Input),
  replay_entries: List(transcript.Entry),
  attempt: Int,
) -> Result(Option(String), Failure) {
  let limits = state.upstream.images
  let held = runtime.clips_held(state.host, limits, history)
  use #(ran, _, unread) <- result.try(
    plain(
      list.try_fold(turn.tool_calls, #([], held, False), fn(acc, call) {
        let #(ran, held, unread) = acc
        let quieted = state.quieted()
        use #(ran, held) <- result.map(run_tool_step(
          state,
          id,
          step,
          attempt,
          limits,
          turn.call_indices,
          #(ran, held),
          call,
        ))
        // `end_turn()` already checked the cell that called it
        let ended = !quieted && state.quieted()
        let left = case ran {
          [#(entry, _, _), ..] if !ended -> python_view.unread(entry.input)
          _ -> False
        }
        #(ran, held, unread || left)
      }),
    )
    |> result.map(fn(folded) { #(list.reverse(folded.0), folded.1, folded.2) }),
  )
  case unread && !state.waiting() {
    True -> state.unquiet()
    False -> Nil
  }
  let results = list.map(ran, fn(item) { item.0 })
  let #(repeats, repeated) =
    repetition.step(state.repeats, list.filter_map(ran, fn(item) { item.2 }))
  let added =
    list.append(
      list.flat_map(ran, fn(item) { item.1 }),
      model_request.repeating(repeated),
    )
  let state = Loop(..state, repeats:)
  use added <- result.try(plain(commit_hooked(state, added, session_info.Tool)))
  use steering <- result.try(plain(state.drain_steering()))
  use _ <- result.try(
    plain(state.commit(
      [],
      session_info.Model,
      None,
      None,
      conversation.no_follow,
    )),
  )
  let call_replay =
    list.map(replay_entries, fn(entry) {
      case entry.input {
        types.Replay(item) ->
          transcript.Entry(
            ..entry,
            input: types.Replay(preparation.replay_repair(item)),
          )
        _ -> entry
      }
    })
  case state.quieted() {
    False ->
      run_step(
        state,
        id,
        model_request.unshift(inputs, [call_replay, results, added, steering]),
        step + 1,
      )
    True ->
      stop_or_continue(
        state,
        id,
        inputs,
        step,
        turn.output,
        [call_replay, results, added, steering],
        steering,
      )
  }
}

fn retry_empty_turn(
  state: Loop,
  request: types.Request,
  answered: Called,
  answer: fn(types.Request) -> Result(Attempt(Called), Failure),
) -> Result(Attempt(Called), Failure) {
  use <- bool.guard(
    !model_request.speechless(answered.turn) || state.allow_empty_reply(),
    Ok(Answered(answered)),
  )
  let nudge = types.User(model_request.speechless_nudge)
  use <- bool.guard(
    !state.publish(view.Retry(
      state.run_id,
      2,
      model_request.speechless_retry,
      0,
    )),
    Error(RunFailed("cancelled")),
  )
  answer(types.Request(..request, input: list.append(request.input, [nudge])))
}

fn run_tool_step(
  state: Loop,
  id: String,
  step: Int,
  attempt: Int,
  limits: types.ImageLimits,
  call_indices: List(#(String, Int)),
  acc: #(
    List(#(transcript.Entry, List(Told), Result(repetition.Cell, Nil))),
    Int,
  ),
  call: types.ToolCall,
) -> Result(
  #(List(#(transcript.Entry, List(Told), Result(repetition.Cell, Nil))), Int),
  String,
) {
  let #(ran, held) = acc
  use binding <- result.try(
    list.find(call_indices, fn(binding) { binding.0 == call.id })
    |> result.replace_error(
      "provider completed a tool call without its output index",
    ),
  )
  let room = limits.clip_budget - held
  use item <- result.map(tool_step.run(
    tool_step_of(state),
    id,
    step,
    attempt,
    binding.1,
    call,
    room,
  ))
  #(
    [item, ..ran],
    held + runtime.clips_held(state.host, limits, [item.0.input]),
  )
}

/// Runs `Stopping` hooks and continues when hooks or steering added input;
/// otherwise finishes the turn cleanly.
fn stop_or_continue(
  state: Loop,
  id: String,
  inputs: List(transcript.Entry),
  step: Int,
  output: List(types.ReplayItem),
  batches: List(List(transcript.Entry)),
  steering: List(transcript.Entry),
) -> Result(Option(String), Failure) {
  case steering {
    [_, ..] -> {
      state.unquiet()
      run_step(state, id, model_request.unshift(inputs, batches), step + 1)
    }
    [] -> {
      use held <- result.try(plain(stopping(state, output)))
      case held {
        [] ->
          Ok(model_request.external_answer(
            state.external_answer,
            state.quieted(),
            output,
          ))
        _ -> {
          state.unquiet()
          let state = Loop(..state, held: state.held + 1)
          run_step(
            state,
            id,
            model_request.unshift(inputs, list.append(batches, [held])),
            step + 1,
          )
        }
      }
    }
  }
}

/// Force the session's selected strategy without sending an ordinary assistant turn.
/// The durable transcript remains unchanged; the next request uses the saved projection.
pub fn compact(
  state: Loop,
  inputs: List(transcript.Entry),
) -> Result(Nil, String) {
  force_compact(state, inputs, hook.Manual)
}

fn force_compact(
  state: Loop,
  inputs: List(transcript.Entry),
  trigger: hook.CompactionTrigger,
) -> Result(Nil, String) {
  use _ <- result.try(checkpoint(state))
  // A forced compaction may size the whole history.
  use #(state, inputs) <- result.try(read_whole(state, inputs))
  // `inputs` accumulates newest-first; strategies read chronological history.
  let original_entries = list.reverse(inputs)
  use original_rows <- result.try(row.history(original_entries))
  use prepared <- result.try(prepare(state, original_entries, trigger))
  let history = compaction.row_inputs(prepared.rows)
  // The projection keeps a verbatim tail, so everything before the shared
  // suffix is what the strategy's replacement stands in for.
  let evicted = compaction.replaced(original_rows, prepared.rows)
  let suffix = list.length(original_rows) - evicted
  // A source-backed fold can change the projection while its verbatim tail
  // still covers every original input. Report that committed change as well.
  let changed = prepared.compacted || evicted > 0
  let _published = case changed {
    True -> {
      // The summary replaced the history the pinned prompt was cached with.
      case state.pin {
        Pinned(..) -> state.report_pin(None)
        Unpinned -> Nil
      }
      state.publish(view.Compacted(
        prepared.observation,
        evicted,
        model_request.display_text(list.take(
          history,
          list.length(history) - suffix,
        )),
      ))
    }
    False ->
      state.publish(view.note(
        "daemon",
        "history already fits; nothing new to compact",
      ))
  }
  state.report_pin(Some(evicted))
  let prompt = case changed {
    True -> provider_request.kernel_prompt(state.prepared)
    False -> request_prompt(state)
  }
  // A forced compaction keeps the default options; an ordinary turn sets effort.
  let compacted = request(state, prompt, compaction.row_entries(prepared.rows))
  state.record_context(
    state.profile,
    state.upstream.protocol,
    route(state),
    types.Request(
      ..compacted,
      options: types.Options(
        ..types.defaults,
        shared_instructions: compacted.options.shared_instructions,
      ),
    ),
    prepared.observation,
    prepared.compacted,
  )
  Ok(Nil)
}

/// The summary of `inputs`, newest first like the other entry points, which a
/// rewind removes. `extra` is the user's own wish for what it should keep.
pub fn summarize_branch(
  state: Loop,
  inputs: List(transcript.Entry),
  extra: Option(String),
) -> Result(String, String) {
  let chronological = list.reverse(inputs)
  use rows <- result.try(row.history(chronological))
  summarize(state, branch_request(state.model, rows, extra))
  |> result.map(fn(summary) { summary.text })
  |> result.map_error(fn(error) { error.reason })
}

/// The summary request for `inputs`, oldest first, which a rewind removes.
/// `extra` is the user's own wish for what it should keep.
pub fn branch_request(
  model: String,
  inputs: List(compaction.Row),
  extra: Option(String),
) -> compaction.SummaryRequest {
  compaction.SummaryRequest(
    model,
    None,
    inputs,
    4096,
    case extra {
      Some(wish) ->
        compaction.branch_summary_instructions
        <> " The user also asks: "
        <> wish
      None -> compaction.branch_summary_instructions
    },
    None,
    compaction.BranchSummary,
  )
}

/// One background call: `request` sent exactly as given — never rebuilt
/// through `prepare`, which could compact or call the summarizer — and
/// recorded under `prefix`. It commits nothing and publishes nothing; it
/// answers the call's usage and its reply's text.
pub type SideReply {
  SideReply(text: String, finish: types.Finish)
}

pub fn side(
  state: CallContext,
  request: types.Request,
  prefix: requests.Prefix,
) -> Result(SideReply, String) {
  auxiliary_turn(state, request, prefix, requests.Side)
  |> result.map(fn(called) {
    SideReply(model_request.visible_text(called.turn), called.turn.finish)
  })
}

pub fn auxiliary(
  state: CallContext,
  request: types.Request,
  prefix: requests.Prefix,
  kind: requests.Kind,
) -> Result(compaction.Answer, String) {
  auxiliary_turn(state, request, prefix, kind)
  |> result.map(fn(called) {
    compaction.Answer(
      called.turn.usage,
      compaction.reply_text(
        model_request.visible_text(called.turn),
        called.turn.finish,
        called.row,
      )
        |> result.map_error(fn(error) { error.reason }),
    )
  })
}

fn auxiliary_turn(
  state: CallContext,
  request: types.Request,
  prefix: requests.Prefix,
  kind: requests.Kind,
) -> Result(Called, String) {
  call(
    state,
    kind,
    request,
    None,
    prefix,
    // An extension may supply prefix metadata for a different request.
    requests.input_chain(
      option.unwrap(request.instructions, ""),
      request.tools,
      request.input,
    ),
    // Only a turn's own call may start or continue what the provider keeps.
    None,
    // Auxiliary calls do not publish stream events.
    fn(_event) { True },
    fn(_event) { types.Continue },
    fn(_attempt, _event) { types.Continue },
    fn(_attempt) { Nil },
    keep_nothing,
    case kind {
      requests.Title | requests.Side -> attempts
      _ -> 1
    },
    faults: no_faults,
    restart: None,
  )
  |> result.try(whole)
  |> result.map_error(model_request.describe(state.upstream, request.model, _))
}

/// What a tool call takes from this turn.
fn tool_step_of(state: Loop) -> ToolStep {
  ToolStep(
    host: state.host,
    prepared: state.prepared,
    acquire: state.acquire,
    images: state.upstream.images,
    generation: state.generation,
    run_id: state.run_id,
    progress_running: state.progress_running,
    progress_finish: state.progress_finish,
    commit: state.commit,
    publish: state.publish,
  )
}

fn hooked(state: Loop, event: hook.Event) -> Result(hook.Answer, String) {
  tool_step.hooked(state.prepared, state.publish, event)
}

fn commit_hooked(
  state: Loop,
  told: List(Told),
  stage: conversation.Stage,
) -> Result(List(transcript.Entry), String) {
  case told {
    [] -> Ok([])
    _ -> {
      let inputs = list.map(told, fn(item) { item.0 })
      let kinds = list.index_map(told, fn(item, offset) { #(offset, item.1) })
      state.commit(
        inputs,
        stage,
        None,
        None,
        conversation.Follow(..conversation.no_follow, kinds:),
      )
    }
  }
}

/// Asks the hooks about a turn's newest user message before its first model
/// call. Their context goes ahead of that call; a block (`None`) ends the
/// turn after telling the user why. The message was committed before any
/// hook saw it, so it stays in the transcript.
fn prompted(
  state: Loop,
  inputs: List(transcript.Entry),
  step: Int,
) -> Result(Option(List(transcript.Entry)), String) {
  case step, inputs {
    0, [transcript.Entry(input: types.User(text), ..), ..]
    | 0, [transcript.Entry(input: types.UserImage(text, _), ..), ..]
    -> {
      use added <- result.map(prompt_hooks(state, text))
      option.map(added, fn(added) { model_request.unshift(inputs, [added]) })
    }
    _, _ -> Ok(Some(inputs))
  }
}

/// Asks the `Prompted` hooks about `text`, a turn's newest user message,
/// and commits the context they give: the rows to read after it. None when
/// a hook blocked the prompt, once the user was told why.
pub fn prompt_hooks(
  state: Loop,
  text: String,
) -> Result(Option(List(transcript.Entry)), String) {
  use hook.Answer(verdict, _, given) <- result.try(hooked(
    state,
    hook.Prompted(text, state.human_prompt),
  ))
  case verdict.block {
    Some(reason) -> {
      state.publish(view.note("hook", "prompt blocked by a hook: " <> reason))
      Ok(None)
    }
    None ->
      list.map(given, tool_step.given_told)
      |> commit_hooked(state, _, session_info.Model)
      |> result.map(Some)
  }
}

/// Asks the hooks when the model ends its turn without a tool call. A block
/// or context becomes the next input and the turn goes on, at most
/// `max_held` times.
fn stopping(
  state: Loop,
  output: List(types.ReplayItem),
) -> Result(List(transcript.Entry), String) {
  output
  |> list.map(message_content.output_text)
  |> list.filter(fn(text) { text != "" })
  |> string.join("\n\n")
  |> stop_hooks(state, _)
}

/// Asks the `Stopping` hooks as a turn ends with `reply`, and commits what
/// they add: rows that keep the turn going. `state.held` is how often they
/// already held this turn, and after `max_held` times they are not asked.
pub fn stop_hooks(
  state: Loop,
  reply: String,
) -> Result(List(transcript.Entry), String) {
  use <- bool.guard(when: state.held >= max_held, return: Ok([]))
  let awaiting = case
    runtime.observe_loaded(state.host, state.session, waiting: 5000)
  {
    Ok(runtime_state.LoadedObservation(kernel: Some(observed), ..)) ->
      python.awaits_wake(observed)
    _ -> False
  }
  use hook.Answer(verdict, by, given) <- result.try(hooked(
    state,
    hook.Stopping(reply, state.held, state.quieted(), awaiting),
  ))
  let block = option.map(verdict.block, hook.Given(by, _))
  let held =
    list.map(list.append(option.values([block]), given), tool_step.given_told)
  commit_hooked(state, held, session_info.Model)
}

const max_held = 8

/// A checkpoint event a client may refuse; a refusal ends the turn cancelled.
fn checkpoint(state: Loop) -> Result(Nil, String) {
  compaction.require(state.publish(view.Checkpoint), "cancelled")
}

/// Tells the session once per run that its strategy sends requests over the
/// trigger because a fold cannot make room, so the cause is seen rather than
/// guessed from a growing context.
fn warn_small(
  state: Loop,
  observation: Option(compaction.Observation),
) -> Loop {
  case observation, state.warned_small {
    Some(compaction.Observation(
      status: "window_too_small",
      source:,
      size: total,
      ..,
    )),
      False
    -> {
      let _published =
        state.publish(view.note(
          "compaction",
          compaction.describe_source(source, total),
        ))
      Loop(..state, warned_small: True)
    }
    _, _ -> state
  }
}

/// The request this turn or a forced compaction prepares: its scoped strategy
/// view of `original`, the chronological history.
fn prepare(
  state: Loop,
  original_entries: List(transcript.Entry),
  trigger: hook.CompactionTrigger,
) -> Result(compaction.Prepared, String) {
  preparation.prepare(
    preparation.Preparation(
      host: state.host,
      kernel: state.prepared,
      model: state.model,
      profile: state.profile,
      upstream: state.upstream,
      instructions: provider_request.prompt_text(request_prompt(state)),
      omitted: omitted(state),
      summarize: summarize(state, _),
      cached: fn() { cached(state) },
      sizing: sizing(state),
      publish: state.publish,
      report: state.report_compacting,
      ask: fn(folding, question) { ask_before_fold(state, folding, question) },
    ),
    original_entries,
    trigger,
  )
}

/// A PreCompact hook's question, asked at the end of the request the fold
/// starts from, as a replayed summary is.
fn ask_before_fold(
  state: Loop,
  folding: compaction.Folding,
  question: String,
) -> Result(String, String) {
  use <- bool.guard(
    !folding.summarizes,
    Error("this fold writes no summary to steer"),
  )
  use <- bool.guard(
    state.overflowed,
    Error("the provider refused the request as too long"),
  )
  use shown <- result.try(folding.request())
  summarize(
    state,
    compaction.SummaryRequest(
      state.model,
      None,
      [],
      hook_answer_tokens,
      question,
      Some(shown.rows),
      compaction.HookQuestion,
    ),
  )
  |> result.map(fn(summary) { summary.text })
  |> result.map_error(fn(error) { error.reason })
}

const hook_answer_tokens = 4096

/// The route this turn's sizes are learned and estimated for.
fn route(state: Loop) -> size.Route {
  clip_cost.route(state.upstream.endpoint, state.model, state.upstream.images)
}

/// How big this turn's requests and rows are: the provider's count of a
/// request when its route has a count endpoint, else the usage it reported
/// for the last request plus an estimate of what arrived since; each row
/// from the reported usage of the calls that wrote and first sent it.
fn sizing(state: Loop) -> compaction.Sizing {
  let route = route(state)
  let prompt = request_prompt(state)
  // A count that fails, or a provider extension's encoder that raises, only
  // leaves the request to the reported and estimated sizes.
  let counted = fn(rows) {
    use count <- option.then(state.upstream.count)
    let request = request(state, prompt, compaction.row_entries(rows))
    case albedo_protect.attempt(fn() { count(request) }) {
      Ok(Ok(tokens)) -> Some(tokens)
      Ok(Error(_)) -> None
      Error(crash) -> {
        log.warning("token count raised: " <> crash)
        None
      }
    }
  }
  compaction.Sizing(
    request: fn(rows) {
      let inputs = compaction.row_inputs(rows)
      measured.request_size(
        counted(rows),
        state.reported,
        inputs,
        size.estimate(route, _),
        fn() {
          let empty = request(state, prompt, [])
          size.estimate_request(
            route,
            option.unwrap(empty.instructions, ""),
            empty.tools,
            inputs,
          )
        },
      )
    },
    rows: fn(rows) {
      row_sizes(runtime.ledger(state.host), state.session, route, rows)
    },
    notes: [],
  )
}

/// Each of `inputs` as reported usage priced the row it came from, else
/// estimated.
pub fn row_sizes(
  ledger: store.Store,
  session: String,
  route: size.Route,
  rows: List(compaction.Row),
) -> List(size.Size) {
  model_request.row_sizes(ledger, session, route, rows)
}

/// The event a stream let through that carried its first output announces
/// the answer.
fn first_output(
  control: types.Control,
  silent: Bool,
  trace: stream_trace.Trace,
  kind: requests.Kind,
  publish: fn(view.Event) -> Bool,
) -> types.Control {
  use <- bool.guard(
    when: control != types.Continue || !silent || !stream_trace.answered(trace),
    return: control,
  )
  responding(kind, publish)
}

/// Stops a stream whose text keeps repeating, and marks why it stopped.
fn stop_looping(
  control: types.Control,
  limit: settings.Limit,
  event: types.Event,
  trace: stream_trace.Trace,
) -> types.Control {
  use <- bool.guard(
    when: control == types.Stop || !runaway.looping(limit, event),
    return: control,
  )
  stream_trace.mark_looped(trace)
  types.Stop
}

/// A provider that answers whole streams no output to announce.
fn whole_output(
  outcome: Result(types.Turn, types.Error),
  trace: stream_trace.Trace,
  kind: requests.Kind,
  publish: fn(view.Event) -> Bool,
) -> Nil {
  use <- bool.guard(
    when: stream_trace.answered(trace) || !model_request.has_output(outcome),
    return: Nil,
  )
  let _control = responding(kind, publish)
  Nil
}

/// Tells the session a turn's model began to answer; compaction and auxiliary
/// calls answer no one.
fn responding(
  kind: requests.Kind,
  publish: fn(view.Event) -> Bool,
) -> types.Control {
  use <- bool.guard(when: kind != requests.Turn, return: types.Continue)
  case publish(view.Responding) {
    True -> types.Continue
    False -> types.Stop
  }
}

/// Streams one provider call, recording one provider request per attempt: what
/// it cost, how it ended, and the prefix identity it went out with. The row
/// id of the attempt that succeeded is answered so its transcript seq can be
/// attached once committed, with the call as it went out. A row that cannot
/// be written is logged and skipped, never a failed turn. Attempts count from
/// `first`; a retryable failure after the stream showed output keeps that
/// output through `salvage` and resumes instead of retrying, unless it was the
/// step's first to loop.
fn call(
  state: CallContext,
  kind: requests.Kind,
  request: types.Request,
  prompt_size: Option(size.Total),
  prefix: requests.Prefix,
  input_chain: String,
  thread: Option(types.Thread),
  publish: fn(view.Event) -> Bool,
  on_event: fn(types.Event) -> types.Control,
  progress_event: fn(Int, types.Event) -> types.Control,
  reset_progress: fn(Int) -> Nil,
  salvage: fn(String) -> Result(List(transcript.Entry), String),
  first: Int,
  faults faults: Faults,
  restart restart: Option(turn.Latch),
) -> Result(Attempt(Called), types.Error) {
  retry_stream(
    fn(attempt) {
      let started_event = case kind {
        requests.Summarizer -> view.Checkpoint
        _ -> view.ProviderStarted
      }
      let gate = option.map(restart, turn.begin_request)
      use _ <- result.try(case publish(started_event) {
        True -> Ok(Nil)
        False -> Error(types.Cancelled)
      })
      // a restart at ProviderStarted never reached the provider.
      use <- bool.guard(
        option.map(restart, turn.restart_pending) |> option.unwrap(False),
        Error(types.Cancelled),
      )
      // Resolved once per attempt: calibration, this call's own included,
      // can move the limit before the call is reported or restored, so the
      // request streamed is the one reported and recorded.
      let request = case prompt_size {
        Some(total) -> extension.as_sent_sized(state.upstream, request, total)
        None -> extension.as_sent(state.upstream, request)
      }
      let started = requests.now()
      let trace = stream_trace.new(started)
      // Only the wire sees the thread: extensions derive requests of their
      // own from the call they are told of, and those must not join it.
      let threaded =
        types.Request(
          ..request,
          options: types.Options(..request.options, thread:),
        )
      let text_limit = repetition.text_limit()
      runaway.reset()
      let marks = state.upstream.cache_marks(request)
      // Saved before the call goes out: one that is stopped or crashes can warm
      // the cache without reporting anything.
      use _ <- result.try(
        keep_warm(state, request, marks, started)
        |> result.map_error(types.InvalidRequest),
      )
      let observation = case kind {
        requests.Turn -> metrics.start(state.upstream.protocol)
        _ -> None
      }
      let streamed =
        state.upstream.stream(threaded, fn(event) {
          metrics.observe(observation, event)
          let silent = !stream_trace.answered(trace)
          stream_trace.observe(trace, event, requests.now())
          model_request.forward_stream_event(
            gate,
            event,
            on_event,
            progress_event,
            attempt,
          )
          |> first_output(silent, trace, kind, publish)
          |> stop_looping(text_limit, event, trace)
        })
        |> result.map_error(fn(error) {
          case error, stream_trace.looped(trace) {
            types.Cancelled, True -> types.Looped
            _, _ -> error
          }
        })
      let outcome = model_request.claim_stream_result(gate, streamed)
      metrics.finish(observation, outcome)
      whole_output(outcome, trace, kind, publish)
      let finished = requests.now()
      let _logged =
        keep_warm(state, request, marks, finished)
        |> result.map_error(log.warning)
      let reported = stream_trace.reported(trace)
      // A failed call costs what its stream last metered.
      let usage = case streamed {
        Ok(turn) -> turn.usage
        Error(_) -> reported.usage
      }
      // The account label is read after the attempt: rotation records which
      // account served while the request streams.
      let row =
        requests.record(
          state.ledger,
          requests.Call(
            state.session,
            kind,
            state.profile,
            provider(state.upstream),
            state.upstream.account(),
            request.model,
            option.map(request.options.effort, types.effort_name),
            started,
            finished,
            case
              option.map(restart, turn.restart_pending) |> option.unwrap(False)
            {
              True ->
                requests.Failed(None, "restarted to include a new message")
              False -> requests.outcome(outcome)
            },
            usage,
            prefix,
            marks,
            state.run_id,
            input_chain,
            stream_trace.streamed(trace),
            reported,
            request.max_output_tokens,
            request.options.output_room,
            option.from_result(outcome)
              |> option.then(requests.kept(prefix.head_hash, request.input, _)),
          ),
        )
      let row = case row {
        Ok(id) -> Some(id)
        Error(error) -> {
          log.warning(
            "provider request record failed for session "
            <> state.session
            <> ": "
            <> error,
          )
          None
        }
      }
      let sent =
        extension.SentCall(
          request,
          prefix,
          usage,
          marks,
          state.profile,
          state.upstream.endpoint,
          state.upstream.protocol,
          started,
          finished,
        )
      // Extensions hear a turn's call as sent, never a rebuilt one.
      report_sent_turn(kind, outcome, state, sent)
      case outcome {
        Ok(turn) -> Ok(Called(attempt, row, turn, sent))
        Error(error) -> Error(error)
      }
    },
    publish,
    state.run_id,
    reset_progress,
    salvage,
    backoff,
    first,
    faults,
  )
  |> restart_or(restart)
}

/// Beyond the lifetime a call asked for: the provider's own retries can hold a
/// call back about a minute before it goes out, and clocks differ a little.
const warmth_spare_ms = 600_000

/// Saves how long the provider may keep the prompt this call carries, counted
/// from `from`. Only a lifetime the call asked for has an end; nobody promises
/// one for what a provider caches by itself.
fn keep_warm(
  state: CallContext,
  request: types.Request,
  marks: List(types.CacheMark),
  from: Int,
) -> Result(Nil, String) {
  // A call that asks for no caching carries a prompt of its own.
  use <- bool.guard(when: !request.options.cache, return: Ok(Nil))
  let lifetimes = list.map(marks, fn(mark) { mark.ttl_seconds })
  let until = case list.reduce(lifetimes, int.max) {
    Ok(seconds) -> from + seconds * 1000 + warmth_spare_ms
    Error(Nil) -> conversation.warm_for_good
  }
  conversation.extend_prompt_warmth(state.ledger, state.session, until)
  |> result.map_error(fn(error) {
    "the end of the prompt's cache could not be saved: " <> error
  })
}

fn report_sent_turn(
  kind: requests.Kind,
  outcome: Result(types.Turn, types.Error),
  state: CallContext,
  sent: extension.SentCall,
) -> Nil {
  case kind, outcome {
    requests.Turn, Ok(_) ->
      case state.report_call {
        Some(report) -> report(sent)
        None -> Nil
      }
    _, _ -> Nil
  }
}

fn restart_or(
  outcome: Result(Attempt(a), types.Error),
  restart: Option(turn.Latch),
) -> Result(Attempt(a), types.Error) {
  use <- bool.guard(
    when: option.map(restart, turn.take_request_restart) |> option.unwrap(False),
    return: Ok(Restarted),
  )
  outcome
}

/// One provider call that ended: the attempt that made it, the request row
/// that it left, the turn that it settled, and the call as it went out.
type Called {
  Called(
    attempt: Int,
    row: Option(Int),
    turn: types.Turn,
    sent: extension.SentCall,
  )
}

/// How a provider call ended for its turn.
pub type Attempt(a) {
  Answered(a)
  Restarted
  /// The stream broke after it showed output; `kept` is the rows that were
  /// committed of it, and the turn goes on from there at attempt `next`.
  Resumed(kept: List(transcript.Entry), next: Int, faults: Faults)
}

/// What went wrong in a step's earlier attempts and is only forgiven so often.
pub type Faults {
  Faults(accepted_timeouts: Int, looped: Bool)
}

pub const no_faults = Faults(0, False)

/// For calls that keep nothing a broken stream showed, so never resume.
fn keep_nothing(_reason: String) -> Result(List(transcript.Entry), String) {
  Ok([])
}

/// The answer of a call that cannot resume.
fn whole(called: Attempt(a)) -> Result(a, types.Error) {
  case called {
    Answered(value) -> Ok(value)
    Resumed(..) -> Error(types.UnexpectedEnd)
    Restarted -> Error(types.Cancelled)
  }
}

/// A request the provider refused as too long, for the model's window or its
/// own size limit, is compacted with the session's strategy and sent once
/// more; a second refusal, or no strategy to compact with, ends the turn and
/// names `/shake`, which drops the media a fold may have to keep.
fn overflowed(
  state: Loop,
  id: String,
  inputs: List(transcript.Entry),
  step: Int,
  called: Result(a, Failure),
  otherwise: fn() -> Result(Option(String), Failure),
) -> Result(Option(String), Failure) {
  case called, state.overflowed {
    Error(ProviderFailed(
      types.Refused(types.ContextTooLong, ..) as error,
      message,
    )),
      True
    -> Error(still_too_large(error, message))
    Error(ProviderFailed(
      types.Refused(types.ContextTooLong, ..) as error,
      message,
    )),
      False
    -> {
      let _published =
        state.publish(view.note(
          "daemon",
          "the provider said the request is too long for the model; compacting and sending it again",
        ))
      let state = Loop(..state, overflowed: True)
      case force_compact(state, inputs, hook.Overflow) {
        Ok(Nil) -> converse(Loop(..state, reported: None), id, inputs, step)
        Error(_) -> Error(still_too_large(error, message))
      }
    }
    _, _ -> otherwise()
  }
}

fn still_too_large(error: types.Error, message: String) -> Failure {
  ProviderFailed(
    error,
    message <> "; compacting the history did not make room" <> shake_hint,
  )
}

/// What a person can do about a history no request can carry.
const shake_hint =
  "; the history is too large to send again, and /shake lists the session's media and drops what it no longer needs"

/// The turn's history with the rows before its cut read in.
fn read_whole(
  state: Loop,
  inputs: List(transcript.Entry),
) -> Result(#(Loop, List(transcript.Entry)), String) {
  case state.window {
    Some(window) ->
      history_prefix.whole(window, inputs)
      |> result.map(fn(inputs) { #(Loop(..state, window: None), inputs) })
    None -> Ok(#(state, inputs))
  }
}

/// Whether the request's shared suffix with the history reaches the newest
/// input before the cut, and so might reach past it into inputs the turn did
/// not read.
fn reaches_cut(state: Loop, extent: provider_request.Extent) -> Bool {
  case state.window {
    Some(window) -> extent.replaced < history_prefix.count(window)
    None -> False
  }
}

/// How many inputs come before the turn's history without being in it.
fn omitted(state: Loop) -> Int {
  option.map(state.window, history_prefix.omitted) |> option.unwrap(0)
}

/// The seqs of this session's transcript rows a request carried.
fn sent_rows(state: Loop, entries: List(transcript.Entry)) -> List(Int) {
  list.filter_map(entries, fn(entry) {
    case entry.source {
      Some(transcript.SourceRef(session, seq)) if session == state.session ->
        Ok(seq)
      _ -> Error(Nil)
    }
  })
}

/// Goes on with an answered call; a resumed one starts the step again from
/// history that ends with what its broken stream showed.
fn go_on(
  state: Loop,
  id: String,
  inputs: List(transcript.Entry),
  step: Int,
  called: Attempt(a),
  answered: fn(a) -> Result(Option(String), Failure),
) -> Result(Option(String), Failure) {
  case called {
    Answered(value) -> answered(value)
    Restarted -> {
      use steering <- result.try(plain(state.drain_steering()))
      use _ <- result.try(plain(checkpoint(state)))
      converse(state, id, model_request.unshift(inputs, [steering]), step)
    }
    Resumed(kept, next, faults) -> {
      use kept <- result.try(
        kept
        |> list.reverse
        |> projection.entries_for_model(
          state.profile,
          state.upstream.protocol,
          preparation.replay_repair,
        )
        |> plain,
      )
      run_step(
        Loop(..state, spent: next - 1, faults:),
        id,
        model_request.unshift(inputs, [list.reverse(kept)]),
        step + 1,
      )
    }
  }
}

/// How the cached count of a turn's call fades, by the cache table's entry
/// for where it went and the request ledger's measure of its head.
fn fading(state: Loop, sent: extension.SentCall) -> Option(cache_fade.Fade) {
  cache_fade.fade(
    cache_ttl.for_call(state.profile, sent.endpoint, sent.request.model),
    sent.marks,
    sent.usage,
    fn() {
      requests.head_tokens(
        runtime.ledger(state.host),
        state.profile,
        sent.request.model,
        sent.prefix.head_hash,
      )
    },
    sent.started_ms,
    sent.finished_ms,
  )
}

/// Attempts per provider call. Waits double from 250ms, so the last retry
/// comes about 32s after the first failure: long enough to outlast a network
/// handoff or a host whose ephemeral ports sit in TIME_WAIT.
const attempts = 8

/// Retries for a call that timed out after the provider accepted it. The
/// provider was generating, and billing, the whole time, and the identical
/// request most likely thinks just as long again, so it gets one more go.
const accepted_timeout_retries = 1

/// Reissue transient transport and gateway failures. A failed attempt that
/// showed nothing is sent again as it was; one that showed output keeps it
/// through `salvage`, and the call resumes from it instead. The first answer
/// of a step that loops is dropped whole and asked for again: its calls never
/// ran, and a model that reads its own repeats may start on another.
/// `sleep` waits out each backoff; the loop passes `backoff`.
pub fn retry_stream(
  run: fn(Int) -> Result(a, types.Error),
  publish: fn(view.Event) -> Bool,
  run_id: String,
  reset_progress: fn(Int) -> Nil,
  salvage: fn(String) -> Result(List(transcript.Entry), String),
  sleep: fn(Int) -> Nil,
  attempt: Int,
  faults: Faults,
) -> Result(Attempt(a), types.Error) {
  case run(attempt) {
    Ok(value) -> Ok(Answered(value))
    Error(error) -> {
      let accepted = model_request.accepted_timeout(error)
      let accepted_timeouts = case accepted {
        True -> faults.accepted_timeouts + 1
        False -> faults.accepted_timeouts
      }
      use <- bool.guard(
        when: attempt >= attempts
          || !model_request.retryable(error)
          || accepted_timeouts > accepted_timeout_retries,
        return: Error(error),
      )
      let reason = model_request.retry_reason(error)
      let delay = int.bitwise_shift_left(250, attempt - 1)
      let first_loop = error == types.Looped && !faults.looped
      let faults =
        Faults(accepted_timeouts, faults.looped || error == types.Looped)
      // Before the retry notice, which discards the attempt's live output.
      let kept = case first_loop {
        True -> Ok([])
        False -> salvage(model_request.cut_off(error))
      }
      let kept = case kept {
        Ok(kept) -> kept
        Error(error) -> {
          log.warning(
            "keeping a broken stream's output failed for run "
            <> run_id
            <> ": "
            <> error,
          )
          []
        }
      }
      use <- bool.guard(
        when: !publish(view.Retry(run_id, attempt + 1, reason, delay)),
        return: Error(types.Cancelled),
      )
      reset_progress(attempt)
      sleep(delay)
      case kept {
        [] ->
          retry_stream(
            run,
            publish,
            run_id,
            reset_progress,
            salvage,
            sleep,
            attempt + 1,
            faults,
          )
        kept -> Ok(Resumed(kept, attempt + 1, faults))
      }
    }
  }
}

/// Wait out a retry's backoff, or less once the run is stopped. A stop raises
/// the worker's latch and wakes it (`turn.cancel` and `turn.cancel_call`), so
/// the wait ends at once and the next attempt finds the run cancelled, rather
/// than holding an interrupted turn for up to 16 s.
pub fn backoff(delay_ms: Int) -> Nil {
  let _woken =
    process.new_selector()
    |> turn.select_stop(Nil)
    |> process.selector_receive(albedo_clock.delay_ms(delay_ms))
  Nil
}

fn request_prompt(state: Loop) -> Prompt {
  provider_request.prompt_for(state.pin, state.prepared)
}

/// The request this loop state implies for one prepared history: its model,
/// tools, and effort setting.
fn request(
  state: Loop,
  prompt: Prompt,
  history: List(transcript.Entry),
) -> types.Request {
  provider_request.request_for(
    state.model,
    state.effort,
    state.prepared,
    state.upstream.images,
    prompt,
    state.rendered,
    history,
  )
}

/// Keeps the pin while compaction has replaced no further inputs. More
/// replaced inputs mean compaction rewrote history, so the cached prompt is
/// already lost: the pin is dropped and the current system prompt is used.
fn settle_pin(state: Loop, extent: provider_request.Extent) -> Loop {
  let pin = provider_request.settled(state.pin, extent)
  case state.pin, pin {
    Pinned(_, None), Pinned(_, head) -> state.report_pin(head)
    Pinned(_, Some(_)), Unpinned -> state.report_pin(None)
    _, _ -> Nil
  }
  Loop(..state, pin:)
}

fn summarize(
  state: Loop,
  request: compaction.SummaryRequest,
) -> Result(compaction.Summary, compaction.SummaryError) {
  let compaction.SummaryRequest(
    model,
    previous,
    evicted,
    max_output_tokens,
    _,
    replay,
    _,
  ) = request
  let compaction.SummaryPrompt(instructions, task) =
    compaction.summary_prompt(request, state.prepared.compaction_policy)
  use <- bool.guard(
    task != None && replay != None,
    Error(compaction.Failed(
      "a custom compaction system prompt requires a standalone request with source history",
    )),
  )
  let summary_request = case replay {
    Some(current) ->
      model_request.replayed_summary(
        model,
        state.effort,
        state.prepared,
        state.upstream.images,
        request_prompt(state),
        state.rendered,
        compaction.row_entries(current),
        case request.purpose {
          compaction.HookQuestion -> "hook"
          _ -> "compaction"
        },
        instructions,
      )
    None ->
      model_request.separate_summary(
        model,
        state.prepared,
        state.upstream.images,
        state.rendered,
        previous,
        compaction.row_entries(evicted),
        instructions,
        task,
      )
  }
  let summary_request =
    types.Request(..summary_request, max_output_tokens: Some(max_output_tokens))
  state.report_compacting(compaction.CallStarted)
  let prefix =
    requests.direct_prefix(
      option.unwrap(summary_request.instructions, ""),
      summary_request.tools,
      summary_request.input,
    )
  let outcome =
    call(
      call_context(state, state.cancel_upstream),
      requests.Summarizer,
      summary_request,
      None,
      prefix,
      requests.input_chain_from_head(prefix.head_hash, summary_request.input),
      None,
      state.publish,
      fn(_) { types.Continue },
      fn(_, _) { types.Continue },
      fn(_) { Nil },
      keep_nothing,
      1,
      faults: no_faults,
      restart: None,
    )
    |> result.try(whole)
    |> result.map_error(fn(error) {
      compaction.Failed(
        "summarizer provider request failed: "
        <> model_request.describe(state.upstream, model, error)
        <> case error {
          // A summary asks with the whole history, which a kept conversation
          // no longer sends on each turn, so it can be the first to not fit.
          types.Refused(types.ContextTooLong, ..) -> shake_hint
          _ -> ""
        },
      )
    })
  state.report_compacting(compaction.CallFinished)
  use called <- result.try(outcome)
  compaction.reply_text(
    model_request.visible_text(called.turn),
    called.turn.finish,
    called.row,
  )
}

/// Whether the provider still holds the session's last turn request in its
/// cache, so a request that extends it reads that prefix: the same model and
/// head as a request sent now, sent or kept warm inside the lifetime its
/// cache marks or the cache table give, with a tenth spare. Once that cache
/// is gone, extending the request would pay full price for all of it, tail
/// included. A provider whose cache has no clock never counts as cached, and
/// neither does one that just refused the request as too long: replaying it
/// would be refused the same.
fn cached(state: Loop) -> Bool {
  use <- bool.guard(state.overflowed, False)
  let now = request(state, request_prompt(state), [])
  let head =
    requests.direct_prefix(option.unwrap(now.instructions, ""), now.tools, [])
    |> fn(prefix) { prefix.head_hash }
  case requests.last_turn(runtime.ledger(state.host), state.session) {
    Ok(Some(#(turn, pings))) -> {
      let entry =
        cache_ttl.for_call(state.profile, state.upstream.endpoint, now.model)
      let latest = list.last(pings) |> result.unwrap(turn)
      let since = case cache_ttl.from_start(entry) {
        True -> latest.started_ms
        False -> latest.finished_ms
      }
      let marks = list.map(turn.cache_marks, fn(mark) { mark.ttl_seconds })
      case cache_ttl.lifetime(marks, entry) {
        None -> False
        Some(_) if turn.model != now.model -> False
        Some(_) if turn.head_hash != head -> False
        Some(seconds) -> requests.now() < since + seconds * 900
      }
    }
    _ -> False
  }
}
