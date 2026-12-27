//// Verify `stop_or_continue` resets `quiet` when steering or a `Stopping` hook
//// keeps a turn open: E2E cannot check `allow_empty_reply` resetting alongside
//// `quieted` in isolation without provider retry plumbing.

import albedo/agent/context/provider_request
import albedo/agent/model_loop/faults
import albedo/agent/model_loop/loop
import albedo/agent/model_loop/repetition
import albedo/kernel/execution/result_view
import albedo/observation/events as view
import albedo/records/turn
import albedo/runtime
import albedo/session/session_fixture
import albedo_model as types
import albedo_sdk/extension
import albedo_sdk/hook
import albedo_sdk/transcript
import gleam/dynamic
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleeunit/should

fn tool_turn(call_id: String) -> types.Turn {
  let item =
    types.replay_item(
      types.Responses,
      dynamic.properties([
        #(dynamic.string("type"), dynamic.string("function_call")),
        #(dynamic.string("id"), dynamic.string("fc_" <> call_id)),
        #(dynamic.string("call_id"), dynamic.string(call_id)),
        #(dynamic.string("name"), dynamic.string("python")),
        #(dynamic.string("arguments"), dynamic.string("{}")),
      ]),
    )
  types.Turn(
    response_id: None,
    output: [item],
    tool_calls: [types.ToolCall(call_id, "python", "{}")],
    usage: None,
    finish: types.ToolCalls,
    thought_ms: None,
    call_indices: [#(call_id, 0)],
    thread: None,
  )
}

fn text_turn(body: String) -> types.Turn {
  let item =
    types.replay_item(
      types.ChatCompletions,
      dynamic.properties([
        #(dynamic.string("role"), dynamic.string("assistant")),
        #(dynamic.string("content"), dynamic.string(body)),
      ]),
    )
  types.Turn(
    response_id: None,
    output: case body {
      "" -> []
      _ -> [item]
    },
    tool_calls: [],
    usage: None,
    finish: types.Complete,
    thought_ms: None,
    call_indices: [],
    thread: None,
  )
}

fn run_case(hold_by_hook: Bool, empty_after_reset: Bool) -> #(Int, Int) {
  let pid = process.spawn(fn() { Nil })
  let stop = turn.latch()
  let activity =
    turn.Running(turn.new_run(
      "run-1",
      pid,
      process.monitor(pid),
      stop,
      turn.Turn(None),
    ))
  let calls = process.new_subject()
  let nudges = process.new_subject()
  let step_ref = process.new_subject()
  process.send(step_ref, 0)
  let steer_pending = process.new_subject()
  process.send(steer_pending, !hold_by_hook)
  let hook_ext = quiet_hook(activity, hold_by_hook)
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [hook_ext])
  session_fixture.initialise(host)
  session_fixture.create(host, "s", "/tmp")
  let assert Ok(prepared) = runtime.prepare_session(host, "s", "/tmp")
  let upstream = scripted_upstream(step_ref, calls, empty_after_reset)
  let state = quiet_loop(host, prepared, upstream, nudges, steer_pending, stop)
  let initial = [
    transcript.Entry(
      types.User("start"),
      Some(1),
      None,
      None,
      Some(transcript.SourceRef("s", 1)),
      None,
      True,
    ),
  ]
  let result = loop.run(state, "run-1", initial, 0)
  result |> should.equal(Ok(Some("done 2")))
  let call_count = drain_count(calls, 0)
  let nudge_count = drain_count(nudges, 0)
  runtime.stop(host)
  #(call_count, nudge_count)
}

fn drain_count(subject: process.Subject(a), count: Int) -> Int {
  case process.receive(subject, 0) {
    Ok(_) -> drain_count(subject, count + 1)
    Error(_) -> count
  }
}

pub fn steering_resets_quiet_and_empty_reply_permission_test() -> Nil {
  run_case(False, False) |> should.equal(#(3, 0))
  run_case(False, True) |> should.equal(#(3, 1))
}

pub fn stopping_hook_resets_quiet_and_empty_reply_permission_test() -> Nil {
  run_case(True, False) |> should.equal(#(3, 0))
  run_case(True, True) |> should.equal(#(3, 1))
}

fn quiet_hook(
  activity: turn.Activity,
  hold_by_hook: Bool,
) -> extension.Extension {
  extension.Extension(
    "quiet-reset-fixture",
    "raises quiet on c1 and optionally holds via Stopping",
    [],
    [
      extension.hook_plugin(fn(_, event) {
        case event {
          hook.Calling(call) if call.id == "c1" -> {
            let _ = turn.quiet(activity, None, False)
            hook.Verdict(..hook.proceed, block: Some("quieted"))
          }
          hook.Stopping(held: 0, ..) if hold_by_hook ->
            hook.Verdict(..hook.proceed, block: Some("keep going"))
          _ -> hook.proceed
        }
      }),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn scripted_upstream(
  step_ref: process.Subject(Int),
  calls: process.Subject(Int),
  empty_after_reset: Bool,
) -> extension.Upstream {
  extension.Upstream(
    endpoint: "fixture",
    protocol: types.Responses,
    stream: fn(_, _) {
      let assert Ok(n) = process.receive(step_ref, 100)
      process.send(step_ref, n + 1)
      process.send(calls, n)
      Ok(case n, empty_after_reset {
        0, _ -> tool_turn("c1")
        1, True -> text_turn("")
        1, False -> tool_turn("c2")
        _, _ -> text_turn("done " <> int.to_string(n))
      })
    },
    explain: fn(_) { None },
    account: fn() { None },
    cache_marks: fn(_) { [] },
    images: types.any_images,
    output: extension.NoCeiling,
    resolved_effort: None,
    model_info: None,
    count: None,
    files: None,
    keeps_threads: False,
  )
}

fn drain_steering(
  steer_pending: process.Subject(Bool),
) -> Result(List(transcript.Entry), String) {
  let assert Ok(send_steer) = process.receive(steer_pending, 100)
  process.send(steer_pending, False)
  case send_steer {
    True ->
      Ok([
        transcript.Entry(
          types.User("steering"),
          Some(2),
          None,
          None,
          Some(transcript.SourceRef("s", 2)),
          None,
          True,
        ),
      ])
    False -> Ok([])
  }
}

fn publish_retry(nudges: process.Subject(Nil), event: view.Event) -> Bool {
  case event {
    view.Retry(reason: "model ended its turn without a reply", ..) ->
      process.send(nudges, Nil)
    _ -> Nil
  }
  True
}

fn quiet_loop(
  host: runtime.Runtime,
  prepared: runtime.Prepared,
  upstream: extension.Upstream,
  nudges: process.Subject(Nil),
  steer_pending: process.Subject(Bool),
  stop: turn.Latch,
) -> loop.Loop {
  loop.Loop(
    "model",
    None,
    host,
    prepared,
    fn() { Error("unused") },
    provider_request.Unpinned,
    upstream,
    publish_retry(nudges, _),
    "gen-1",
    accept_progress,
    accept_progress,
    ignore_report,
    ignore_report,
    fn(inputs, _, _, _, _) {
      Ok(
        list.index_map(inputs, fn(input, index) {
          transcript.Entry(
            input,
            Some(1),
            None,
            None,
            Some(transcript.SourceRef("s", index + 1)),
            None,
            True,
          )
        }),
      )
    },
    fn(_, _, _, _, _, _) { Nil },
    fn() { drain_steering(steer_pending) },
    ignore_report,
    ignore_report,
    "s",
    "provider",
    "run-1",
    None,
    ignore_report,
    False,
    None,
    0,
    fn(_) { Ok([]) },
    0,
    faults.none,
    fn() { Ok(loop.Unchanged) },
    fn() { turn.quieted(stop) },
    fn() { turn.quieted(stop) },
    fn() { turn.waiting(stop) },
    fn() { turn.unquiet(stop) },
    repetition.new(),
    True,
    False,
    None,
    Some("start"),
    result_view.fresh(),
    None,
    upstream,
  )
}

fn accept_progress(_: Int, _: Int, _: Int, _: String, _: String) -> Bool {
  True
}

fn ignore_report(_: a) -> Nil {
  Nil
}
