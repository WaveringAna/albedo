//// Defects: the loop announcing that a turn's model responds before any
//// output (at the request's start, on an empty delta, or for a request a
//// restart cut off before it answered, or one that failed first), more than
//// once for one request, not at all for tool call arguments or for a
//// provider that answers whole, or not right after the first output.

import albedo/context/provider_request
import albedo/kernel/result_view
import albedo/model_loop/history_prefix
import albedo/model_loop/loop
import albedo/model_loop/repetition
import albedo/observation/events as view
import albedo/runtime
import albedo/session/session_fixture
import albedo/session/turn
import albedo/support/store_fixture
import albedo_model as types
import albedo_property
import albedo_protect
import albedo_sdk/compaction
import albedo_sdk/extension
import albedo_sdk/hook
import albedo_sdk/transcript
import gleam/dynamic
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import qcheck

/// One provider request: whether a new message restarts it before it
/// streams, what it streams, and how it ends.
type Request {
  Request(
    restart: Bool,
    events: List(types.Event),
    result: Result(types.Turn, types.Error),
  )
}

pub fn thinking_announces_once_right_after_its_first_output_test() -> Nil {
  let assert #(Ok(_), log) =
    run([
      Request(
        False,
        [
          types.Started("r1"),
          types.ThinkingDelta(""),
          types.ThinkingDelta("hm"),
          types.TextDelta(0, 0, "hi"),
          types.TextDelta(0, 0, " there"),
        ],
        Ok(text_turn("hi there")),
      ),
    ])
  assert log == ["thinking:hm", "responding", "text:hi", "text: there"]
}

pub fn a_whole_answer_announces_once_test() -> Nil {
  let assert #(Ok(_), log) = run([Request(False, [], Ok(text_turn("done")))])
  assert log == ["responding"]
}

pub fn each_request_that_answers_announces_test() -> Nil {
  let assert #(Ok(_), log) =
    run([
      Request(
        False,
        [
          types.CallStarted(0, "c1", "python"),
          types.ArgumentsDelta(0, "python", ""),
          types.ArgumentsDelta(0, "python", "{}"),
        ],
        Ok(tool_turn("c1")),
      ),
      Request(False, [types.TextDelta(0, 0, "ok")], Ok(text_turn("ok"))),
    ])
  assert log == ["responding", "text:ok", "responding"]
}

pub fn a_tool_turn_reads_a_refused_prefix_once_test() -> Nil {
  check_reads([True], True, 1)
}

/// Each probe and the final request can independently need a prefix row.
/// A turn with no matches must never read the prefix, even after tool calls.
pub fn turn_history_read_budget_model_test() -> Nil {
  let probes =
    albedo_property.sequence(
      [
        #(1, qcheck.return(True)),
        #(2, qcheck.return(False)),
      ],
      0,
      4,
    )
  use #(probes, request, tools) <- albedo_property.run(
    12,
    qcheck.tuple3(probes, qcheck.bool(), qcheck.bounded_int(0, 3)),
  )
  check_reads(probes, request, tools)
}

fn check_reads(probes: List(Bool), request: Bool, tools: Int) -> Nil {
  let repeated = types.Assistant("repeated")
  let head = fn(matches) {
    case matches {
      True -> repeated
      False -> types.User("memory")
    }
  }
  let whole =
    [repeated, types.User("before"), types.User("start")]
    |> list.index_map(fn(input, index) {
      let source = transcript.SourceRef("s", index + 1)
      transcript.Entry(input, None, None, None, Some(source), None, True)
    })
  let key = history_prefix.Key(3, "provider", types.Responses, [], 0)
  let assert Ok(#(prefix, tail)) = history_prefix.split(whole, key)
  let strategy =
    compaction.Strategy(
      "fixture",
      fn(context: compaction.Context, history) {
        let tail = list.drop(history, 2)
        list.each(probes, fn(probe) {
          let _size = context.sizing.request([head(probe), ..tail])
          Nil
        })
        Ok(compaction.View([head(request), ..tail], None, False, 1))
      },
      fn(_, _) { Error("unexpected fold") },
      False,
      fn(_, _) { Ok(Some(3)) },
    )
  let plugin = blocker()
  let plugin =
    extension.Extension(..plugin, plugins: [
      extension.CompactionPlugin(strategy),
      ..plugin.plugins
    ])
  let script =
    list.repeat(Nil, tools)
    |> list.index_map(fn(_, index) {
      Request(False, [], Ok(tool_turn("c" <> int.to_string(index))))
    })
    |> list.append([Request(False, [], Ok(text_turn("done")))])
  use state, events <- scripted(script, plugin)
  // Restore usage before the first count. The saved head no longer matches,
  // so the loop must keep the read even when it drops the measurement.
  let assert Ok(_) =
    store_fixture.write(
      runtime.ledger(state.host),
      "INSERT INTO provider_requests(session,seq,kind,profile,provider,model,
       started_ms,finished_ms,outcome,head_hash,inputs,input_tokens,output_tokens)
     VALUES('s',1,'turn','provider','responses:fixture','model',0,1,'ok','old',1,2,1)",
      [],
    )
  let window =
    history_prefix.window(prefix, fn(_) { Error("unexpected user read") }, fn() {
      process.send(events, "read")
      Ok(whole)
    })
  let route =
    extension.Upstream(
      ..state.upstream,
      count: Some(fn(_) {
        process.send(events, "count")
        Ok(10)
      }),
    )
  let state = loop.Loop(..state, upstream: route, window: Some(window))
  let assert Ok(_) =
    loop.run(state, "run-1", history_prefix.history(prefix, tail), 0)
  let log = drain(events, [])
  let budget = case request || list.contains(probes, True) {
    True -> 1
    False -> 0
  }
  assert list.count(log, fn(event) { event == "read" }) == budget
  assert list.count(log, fn(event) { event == "count" })
    == list.length(probes) * { tools + 1 }
  assert list.count(log, fn(event) { event == "responding" }) == tools + 1
  assert !history_prefix.loaded(window)
}

pub fn a_request_restarted_before_it_answers_announces_nothing_test() -> Nil {
  let assert #(Ok(_), log) =
    run([
      Request(True, [types.TextDelta(0, 0, "late")], Ok(text_turn("late"))),
      Request(False, [types.TextDelta(0, 0, "fresh")], Ok(text_turn("fresh"))),
    ])
  assert log == ["text:fresh", "responding"]
}

pub fn a_request_that_fails_before_it_answers_announces_nothing_test() -> Nil {
  let assert #(Error(_), log) =
    run([Request(False, [types.Started("r1")], Error(types.Cancelled))])
  assert log == []
}

fn run(
  script: List(Request),
) -> #(Result(Option(String), String), List(String)) {
  use state, published <- scripted(script, blocker())
  let initial = [
    transcript.Entry(types.User("start"), Some(1), None, None, None, None, True),
  ]
  let result =
    loop.run(state, "run-1", initial, 0)
    |> option_text
  #(result, drain(published, []))
}

fn scripted(
  script: List(Request),
  plugin: extension.Extension,
  check: fn(loop.Loop, Subject(String)) -> a,
) -> a {
  let stop = turn.latch()
  let self = process.self()
  let run =
    turn.new_run("run-1", self, process.monitor(self), stop, turn.Turn(None))
  let requests = process.new_subject()
  list.each(script, process.send(requests, _))
  let published = process.new_subject()
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [plugin])
  session_fixture.initialise(host)
  session_fixture.create(host, "s", "/tmp")
  let assert Ok(prepared) = runtime.prepare_session(host, "s", "/tmp")
  let state =
    fixture_loop(host, prepared, upstream(requests, run), published, stop)
  use <- albedo_protect.finally(after: fn() { runtime.stop(host) })
  check(state, published)
}

fn option_text(
  result: Result(Option(String), loop.Failure),
) -> Result(Option(String), String) {
  case result {
    Ok(text) -> Ok(text)
    Error(_) -> Error("failed")
  }
}

fn drain(subject: Subject(String), log: List(String)) -> List(String) {
  case process.receive(subject, 0) {
    Ok(entry) -> drain(subject, [entry, ..log])
    Error(Nil) -> list.reverse(log)
  }
}

fn upstream(requests: Subject(Request), run: turn.Run) -> extension.Upstream {
  extension.Upstream(
    endpoint: "fixture",
    protocol: types.Responses,
    stream: fn(_, on_event) {
      let assert Ok(request) = process.receive(requests, 100)
      case request.restart {
        True -> turn.restart_request(run)
        False -> Nil
      }
      list.each(request.events, fn(event) {
        let _control = on_event(event)
        Nil
      })
      request.result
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
  )
}

fn record(published: Subject(String), event: view.Event) -> Bool {
  case event {
    view.Responding -> process.send(published, "responding")
    view.Text(text:, ..) if text != "" ->
      process.send(published, "text:" <> text)
    view.Thinking(text:, ..) if text != "" ->
      process.send(published, "thinking:" <> text)
    _ -> Nil
  }
  True
}

/// Blocks every tool call, so a turn goes on to its next request without a
/// kernel.
fn blocker() -> extension.Extension {
  extension.Extension(
    "responding-fixture",
    "blocks every tool call",
    [],
    [
      extension.hook_plugin(fn(_, event) {
        case event {
          hook.Calling(_) ->
            hook.Verdict(..hook.proceed, block: Some("blocked"))
          _ -> hook.proceed
        }
      }),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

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
    output: [item],
    tool_calls: [],
    usage: None,
    finish: types.Complete,
    thought_ms: None,
    call_indices: [],
    thread: None,
  )
}

fn fixture_loop(
  host: runtime.Runtime,
  prepared: runtime.Prepared,
  upstream: extension.Upstream,
  published: Subject(String),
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
    record(published, _),
    "gen-1",
    accept_progress,
    accept_progress,
    ignore,
    ignore,
    fn(_, _, _, _, _) { Ok(#(1, Some(1))) },
    fn(_, _, _, _, _, _) { Nil },
    fn() { Ok(#(2, [])) },
    ignore,
    ignore,
    "s",
    "provider",
    "run-1",
    None,
    ignore,
    False,
    0,
    fn(_) { Ok(#(1, [])) },
    0,
    0,
    fn() { Ok(loop.Unchanged) },
    fn() { turn.quieted(stop) },
    fn() { turn.quieted(stop) },
    fn() { turn.unquiet(stop) },
    repetition.new(),
    False,
    False,
    Some(stop),
    Some("start"),
    result_view.fresh(),
    None,
  )
}

fn accept_progress(_: Int, _: Int, _: Int, _: String, _: String) -> Bool {
  True
}

fn ignore(_: a) -> Nil {
  Nil
}
