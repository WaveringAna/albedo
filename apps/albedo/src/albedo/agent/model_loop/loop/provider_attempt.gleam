//// One attempt at a provider call: the request it streams, how long the
//// provider may keep the prompt it carries, and the request row that says what
//// it cost and how it ended. Whether another attempt follows is the loop's.

import albedo/agent/model_loop/model_request
import albedo/agent/model_loop/retry_metrics
import albedo/agent/model_loop/runaway
import albedo/observation/events as view
import albedo/platform/settings/repetition
import albedo/records/history/prompt_pins
import albedo/records/storage/requests
import albedo/records/storage/stream_trace
import albedo/records/turn
import albedo/telemetry/metrics
import albedo_env/log
import albedo_model as types
import albedo_model/size
import albedo_sdk/compaction
import albedo_sdk/extension
import albedo_sdk/settings
import albedo_sdk/store
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// A provider call as every attempt at it makes it.
pub type Call {
  Call(
    ledger: store.Store,
    upstream: extension.Upstream,
    session: String,
    profile: String,
    run_id: String,
    /// Hears a turn's successful call as it went out.
    report_call: Option(fn(extension.SentCall) -> Nil),
    kind: requests.Kind,
    request: types.Request,
    /// The size the output limit is resolved from; None estimates it.
    prompt_size: Option(size.Total),
    prefix: requests.Prefix,
    input_chain: String,
    /// The provider's copy of the conversation to start or continue.
    thread: Option(types.Thread),
    publish: fn(view.Event) -> Bool,
    on_event: fn(types.Event) -> types.Control,
    progress_event: fn(Int, types.Event) -> types.Control,
    restart: Option(turn.Latch),
  )
}

/// One provider call that ended: the attempt that made it, the request row
/// that it left, the turn that it settled, and the call as it went out.
pub type Called {
  Called(
    attempt: Int,
    row: Option(Int),
    turn: types.Turn,
    sent: extension.SentCall,
  )
}

/// Streams the call once and records it, whether it succeeds or not.
pub fn run(call: Call, attempt: Int) -> Result(Called, types.Error) {
  // The stream callback runs in the stream's own process and is copied there
  // with everything it captures: it takes these fields, not the call.
  let Call(upstream:, kind:, publish:, on_event:, progress_event:, restart:, ..) =
    call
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
  use <- bool.guard(restart_pending(restart), Error(types.Cancelled))
  // Resolved once per attempt: calibration, this call's own included,
  // can move the limit before the call is reported or restored, so the
  // request streamed is the one reported and recorded.
  let request = case kind, call.prompt_size, call.request.max_output_tokens {
    requests.Summarizer, None, Some(limit) -> {
      let sent =
        extension.as_sent(
          upstream,
          types.Request(..call.request, max_output_tokens: None),
        )
      let cap = compaction.output_cap(sent.max_output_tokens, limit)
      types.Request(..sent, max_output_tokens: Some(cap))
    }
    _, Some(total), _ -> extension.as_sent_sized(upstream, call.request, total)
    _, None, _ -> extension.as_sent(upstream, call.request)
  }
  let started = requests.now()
  let trace = stream_trace.new(started)
  // Only the wire sees the thread: extensions derive requests of their
  // own from the call they are told of, and those must not join it.
  let threaded =
    types.Request(
      ..request,
      options: types.Options(..request.options, thread: call.thread),
    )
  let text_limit = repetition.text_limit()
  runaway.reset()
  let marks = upstream.cache_marks(request)
  // Saved before the call goes out: one that is stopped or crashes can warm
  // the cache without reporting anything.
  use _ <- result.try(
    keep_warm(call, request, marks, started)
    |> result.map_error(types.InvalidRequest),
  )
  let observation =
    retry_metrics.start_attempt(kind, upstream.protocol, attempt)
  let streamed =
    upstream.stream(threaded, fn(event) {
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
  retry_metrics.finish_attempt(observation, outcome)
  whole_output(outcome, trace, kind, publish)
  let finished = requests.now()
  let _logged =
    keep_warm(call, request, marks, finished)
    |> result.map_error(log.warning)
  let reported = stream_trace.reported(trace)
  let sent =
    extension.SentCall(
      request,
      call.prefix,
      // A failed call costs what its stream last metered.
      case streamed {
        Ok(turn) -> turn.usage
        Error(_) -> reported.usage
      },
      marks,
      call.profile,
      upstream.endpoint,
      upstream.protocol,
      started,
      finished,
    )
  let row = record(call, sent, outcome, stream_trace.streamed(trace), reported)
  // Extensions hear a turn's call as sent, never a rebuilt one.
  report_sent_turn(call, outcome, sent)
  result.map(outcome, Called(attempt, row, _, sent))
}

fn restart_pending(restart: Option(turn.Latch)) -> Bool {
  option.map(restart, turn.restart_pending) |> option.unwrap(False)
}

/// The id of the attempt's request row. A row that cannot be written is
/// logged and skipped.
fn record(
  call: Call,
  sent: extension.SentCall,
  outcome: Result(types.Turn, types.Error),
  streamed: stream_trace.Streamed,
  reported: stream_trace.Reported,
) -> Option(Int) {
  let request = sent.request
  let row =
    requests.record(
      call.ledger,
      requests.Call(
        call.session,
        call.kind,
        call.profile,
        provider(call.upstream),
        // Read after the attempt: rotation records which account served while
        // the request streams.
        call.upstream.account(),
        request.model,
        option.map(request.options.effort, types.effort_name),
        sent.started_ms,
        sent.finished_ms,
        case restart_pending(call.restart) {
          True -> requests.Failed(None, "restarted to include a new message")
          False -> requests.outcome(outcome)
        },
        sent.usage,
        sent.prefix,
        sent.marks,
        call.run_id,
        call.input_chain,
        streamed,
        reported,
        request.max_output_tokens,
        request.options.output_room,
        option.from_result(outcome)
          |> option.then(requests.kept(sent.prefix.head_hash, request.input, _)),
      ),
    )
  case row {
    Ok(id) -> Some(id)
    Error(error) -> {
      log.warning(
        "provider request record failed for session "
        <> call.session
        <> ": "
        <> error,
      )
      None
    }
  }
}

/// How requests reach `upstream`, as their rows name it.
pub fn provider(upstream: extension.Upstream) -> String {
  types.protocol_name(upstream.protocol) <> ":" <> upstream.endpoint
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

/// Beyond the lifetime a call asked for: the provider's own retries can hold a
/// call back about a minute before it goes out, and clocks differ a little.
const warmth_spare_ms = 600_000

/// Saves how long the provider may keep the prompt this call carries, counted
/// from `from`. Only a lifetime the call asked for has an end; nobody promises
/// one for what a provider caches by itself.
fn keep_warm(
  call: Call,
  request: types.Request,
  marks: List(types.CacheMark),
  from: Int,
) -> Result(Nil, String) {
  // A call that asks for no caching carries a prompt of its own.
  use <- bool.guard(when: !request.options.cache, return: Ok(Nil))
  let lifetimes = list.map(marks, fn(mark) { mark.ttl_seconds })
  let until = case list.reduce(lifetimes, int.max) {
    Ok(seconds) -> from + seconds * 1000 + warmth_spare_ms
    Error(Nil) -> prompt_pins.warm_for_good
  }
  prompt_pins.extend_prompt_warmth(call.ledger, call.session, until)
  |> result.map_error(fn(error) {
    "the end of the prompt's cache could not be saved: " <> error
  })
}

fn report_sent_turn(
  call: Call,
  outcome: Result(types.Turn, types.Error),
  sent: extension.SentCall,
) -> Nil {
  case call.kind, outcome {
    requests.Turn, Ok(_) ->
      case call.report_call {
        Some(report) -> report(sent)
        None -> Nil
      }
    _, _ -> Nil
  }
}
