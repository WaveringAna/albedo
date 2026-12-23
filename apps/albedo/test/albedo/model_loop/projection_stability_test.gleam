//// A turn holds the rows it wrote itself: inline pictures, no source, its own
//// timestamps. Compaction reads the same rows back from storage, where pictures
//// are stored references and rows carry sources. When the host lines the two
//// lists up by comparing, a miss drops the time on a tool result and breaks the
//// provider's cached prefix. Random sessions drive the real commit, opening,
//// projection and request building, checking that the request from the turn's
//// entries equals the one from a fresh read, that every history row keeps its
//// own time, and that a request without a fold or protocol switch extends the
//// previous one.

import albedo/composition/extensions
import albedo/context/preparation
import albedo/context/provider_request
import albedo/history/conversation
import albedo/kernel/result_view
import albedo/model_loop/model_request
import albedo/runtime
import albedo/session/family as core_family
import albedo/session/session_history
import albedo/support/store_fixture
import albedo_clock
import albedo_ext_lcm/extension as lcm_extension
import albedo_ext_lcm/memory
import albedo_ext_persistent_agent
import albedo_ext_rolling/extension as rolling_extension
import albedo_lcm as lcm
import albedo_model as types
import albedo_property
import albedo_protect
import albedo_rolling as rolling
import albedo_sdk/compaction
import albedo_sdk/projection
import albedo_sdk/session_info
import albedo_sdk/store
import albedo_sdk/transcript
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import qcheck.{type Generator}
import sqlight

const model = "model"

const chat_provider = "provider"

const responses_provider = "responses-provider"

type Strategy {
  CodingLcm
  PersistentAgent
  Rolling
}

type Wire {
  ChatWire
  ResponsesWire
}

type Call {
  Call(name: String, pictures: Int)
}

type Event {
  User(String)
  Reload(Option(Wire))
  Step(
    text: String,
    calls: List(Call),
    added: Option(String),
    steering: Option(String),
    reasoning: Option(String),
  )
  Fold
}

type State {
  State(
    host: runtime.Runtime,
    session: String,
    provider: String,
    protocol: types.Protocol,
    kernel: runtime.Prepared,
    /// Newest first, as the loop holds them.
    live: List(transcript.Entry),
    rendered: result_view.Rendered,
    next_call: Int,
    last: Option(List(types.Input)),
    /// Whether a fold or protocol switch happened since the last request.
    changed: Bool,
  )
}

pub fn coding_lcm_requests_stay_stable_model_test_() -> albedo_property.Timed {
  albedo_property.within(120, fn() { property(CodingLcm) })
}

pub fn persistent_agent_requests_stay_stable_model_test_() -> albedo_property.Timed {
  albedo_property.within(120, fn() { property(PersistentAgent) })
}

pub fn rolling_requests_stay_stable_model_test_() -> albedo_property.Timed {
  albedo_property.within(120, fn() { property(Rolling) })
}

fn property(strategy: Strategy) -> Nil {
  let host = host(strategy)
  albedo_protect.finally(
    fn() {
      use events <- albedo_property.run(15, events())
      run_case(host, events)
    },
    fn() { runtime.stop(host) },
  )
}

fn run_case(host: runtime.Runtime, events: List(Event)) -> Nil {
  let session = "s" <> int.to_string(unique_integer())
  let assert Ok(_) =
    conversation.create(
      runtime.ledger(host),
      session_info.Info(
        session,
        "new session",
        "/tmp",
        chat_provider,
        model,
        types.ChatCompletions,
        session_info.Idle,
        None,
        None,
        None,
        False,
        None,
        None,
        None,
      ),
    )
  let assert Ok(kernel) = runtime.prepare_session(host, session, "/tmp")
  let start =
    State(
      host,
      session,
      chat_provider,
      types.ChatCompletions,
      kernel,
      [],
      result_view.fresh(),
      0,
      None,
      False,
    )
  let _ = list.fold(events, start, apply)
  Nil
}

fn host(strategy: Strategy) -> runtime.Runtime {
  let #(installed, enabled) = case strategy {
    CodingLcm -> #(
      [
        memory.extension(),
        lcm_extension.configured_extension(lcm.Config(
          Some(100_000),
          Some(90),
          1,
        )),
      ],
      ["lcm-memory", "coding-lcm"],
    )
    PersistentAgent -> #(
      [memory.extension(), albedo_ext_persistent_agent.extension()],
      ["lcm-memory", "persistent-agent"],
    )
    Rolling -> #(
      [
        rolling_extension.configured_extension(rolling.Config(
          Some(100_000),
          90,
          25,
        )),
      ],
      ["rolling"],
    )
  }
  let assert Ok(host) =
    runtime.start_with_config(":memory:", extensions.Config(installed, enabled))
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = core_family.initialise(ledger)
  host
}

fn apply(state: State, event: Event) -> State {
  case event {
    User(text) -> {
      let assert [_] = commit(state, [types.User(text)], session_info.Idle)
        as "one user row"
      request(reload(state))
    }
    Reload(switch) -> {
      let #(provider, protocol) = case switch {
        None -> #(state.provider, state.protocol)
        Some(ChatWire) -> #(chat_provider, types.ChatCompletions)
        Some(ResponsesWire) -> #(responses_provider, types.Responses)
      }
      let switched = provider != state.provider || protocol != state.protocol
      let state =
        State(..state, provider:, protocol:, changed: state.changed || switched)
      request(reload(state))
    }
    Fold -> {
      let history =
        list.map(list.reverse(state.live), fn(entry) { entry.input })
      let _ = case prepare(state, history, "", True, summarize) {
        Ok(_) -> Nil
        Error(_) -> Nil
      }
      request(State(..state, changed: True))
    }
    Step(text, calls, added, steering, reasoning) ->
      step(state, text, calls, added, steering, reasoning)
  }
}

/// One assistant reply and the rows its step commits: results with inline
/// pictures, an optional note and steering, held as the loop holds them.
fn step(
  state: State,
  text: String,
  calls: List(Call),
  added: Option(String),
  steering: Option(String),
  reasoning: Option(String),
) -> State {
  let assigned =
    list.index_map(calls, fn(call, index) {
      let number = state.next_call + index
      #(call, "c" <> int.to_string(number), number)
    })
  let state = State(..state, next_call: state.next_call + list.length(calls))
  let named = list.map(assigned, fn(item) { #(item.1, item.0.name) })
  let replay = case state.protocol {
    types.ChatCompletions -> [types.Replay(reply_chat(text, named))]
    types.Responses ->
      list.map(
        reply_responses(text, named, reasoning, state.next_call),
        types.Replay,
      )
  }
  let replay_times = commit(state, replay, session_info.Model)
  let live_replay = case calls {
    [] -> stamped(replay, replay_times)
    _ ->
      stamped(
        list.map(replay, fn(input) {
          case input {
            types.Replay(item) -> types.Replay(preparation.replay_repair(item))
            other -> other
          }
        }),
        replay_times,
      )
  }
  let results =
    list.map(assigned, fn(item) {
      let #(call, id, number) = item
      let output =
        types.ToolOutput(
          id,
          output(call.name, text),
          pictures(call.pictures, number),
        )
      let assert [timestamp] = commit(state, [output], session_info.Tool)
        as "one result row"
      transcript.Entry(output, Some(timestamp), None, None, None, None, True)
    })
  let added_entries = case added {
    None -> []
    Some(note) -> {
      let #(input, timestamp) = commit_note(state, note, session_info.Tool)
      [transcript.Entry(input, Some(timestamp), None, None, None, None, True)]
    }
  }
  let steering_entries = case steering {
    None -> []
    Some(said) -> {
      let input = types.User(said)
      let assert [timestamp] = commit(state, [input], session_info.Model)
        as "one steering row"
      [transcript.Entry(input, Some(timestamp), None, None, None, None, True)]
    }
  }
  let batches = case calls {
    [] -> [live_replay, added_entries, steering_entries]
    _ -> [live_replay, results, added_entries, steering_entries]
  }
  let live = model_request.unshift(state.live, batches)
  let state = State(..state, live:)
  case calls, added, steering {
    [], None, None -> state
    _, _, _ -> request(state)
  }
}

fn stamped(
  inputs: List(types.Input),
  timestamps: List(Int),
) -> List(transcript.Entry) {
  list.zip(inputs, timestamps)
  |> list.map(fn(pair) {
    transcript.Entry(pair.0, Some(pair.1), None, None, None, None, True)
  })
}

/// Commits `inputs` and stamps each row with its own second, so a row that
/// takes another equal row's time shows in the request.
fn commit(
  state: State,
  inputs: List(types.Input),
  stage: session_info.Stage,
) -> List(Int) {
  let assert Ok(_) =
    conversation.commit_from(
      runtime.ledger(state.host),
      state.session,
      inputs,
      stage,
      Some(state.provider),
    )
  stamp_rows(state, list.length(inputs))
}

fn commit_note(
  state: State,
  text: String,
  stage: session_info.Stage,
) -> #(types.Input, Int) {
  let #(input, kind) = transcript.note_row("daemon", text)
  let assert Ok(_) =
    conversation.commit_notes(
      runtime.ledger(state.host),
      state.session,
      [#(input, kind)],
      stage,
    )
  let assert [timestamp] = stamp_rows(state, 1) as "one note row"
  #(input, timestamp)
}

fn stamp_rows(state: State, count: Int) -> List(Int) {
  let ledger = runtime.ledger(state.host)
  let assert Ok(snapshot) =
    conversation.committed_snapshot(ledger, state.session)
  let first = snapshot.upper - count + 1
  list.repeat(Nil, count)
  |> list.index_map(fn(_, index) {
    stamp_row(ledger, state.session, first + index)
  })
}

fn stamp_row(ledger: store.Store, session: String, seq: Int) -> Int {
  let timestamp = 1_700_000_000_000 + seq * 1000
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "UPDATE transcript SET timestamp=? WHERE session=? AND seq=?",
      [sqlight.int(timestamp), sqlight.text(session), sqlight.int(seq)],
    )
  timestamp
}

/// A new turn reads its history from storage.
fn reload(state: State) -> State {
  State(..state, live: open(state), rendered: result_view.fresh())
}

/// The session's rows as the current provider and protocol read them, newest
/// first.
fn open(state: State) -> List(transcript.Entry) {
  let ledger = runtime.ledger(state.host)
  let assert Ok(snapshot) =
    conversation.committed_snapshot(ledger, state.session)
  let assert Ok(opened) =
    session_history.opening(
      ledger,
      state.session,
      state.provider,
      state.protocol,
      snapshot.upper,
      None,
      None,
    )
  opened.entries
}

fn prepare(
  state: State,
  history: List(types.Input),
  instructions: String,
  force: Bool,
  summarize: fn(compaction.SummaryRequest) ->
    Result(compaction.Summary, compaction.SummaryError),
) -> Result(compaction.Prepared, String) {
  runtime.prepare_view_scoped(
    state.host,
    state.kernel,
    model,
    model,
    None,
    instructions,
    summarize,
    history,
    force,
    fn(_) { Nil },
    fn(rows) {
      rows
      |> list.reverse
      |> list.map(fn(row: transcript.SourcedEntry) {
        transcript.Entry(..row.entry, source: Some(row.source))
      })
      |> projection.entries_for_model(
        state.provider,
        state.protocol,
        preparation.replay_repair,
      )
      |> result.map(fn(entries) {
        preparation.sizing_history(list.reverse(entries))
      })
    },
    fn() { False },
    None,
    compaction.no_lifecycle,
  )
}

fn summarize(
  _request: compaction.SummaryRequest,
) -> Result(compaction.Summary, compaction.SummaryError) {
  Ok(compaction.Summary("folded", False, None))
}

fn no_summary(
  _request: compaction.SummaryRequest,
) -> Result(compaction.Summary, compaction.SummaryError) {
  Error(compaction.Failed("a projection never summarizes"))
}

/// The request the loop would send now, checked against one built from a
/// fresh read of the same rows.
fn request(state: State) -> State {
  case state.live {
    [] -> state
    _ -> {
      let prompt = provider_request.kernel_prompt(state.kernel)
      let instructions = provider_request.prompt_text(prompt)
      let live_entries = list.reverse(state.live)
      let assert Ok(prepared_live) =
        prepare(
          state,
          list.map(live_entries, fn(entry) { entry.input }),
          instructions,
          False,
          no_summary,
        )
      let built_live =
        provider_request.build(
          model,
          None,
          state.kernel,
          types.any_images,
          prompt,
          live_entries,
          prepared_live,
          state.rendered,
        )
      let stored_entries = list.reverse(open(state))
      let assert Ok(prepared_stored) =
        prepare(
          state,
          list.map(stored_entries, fn(entry) { entry.input }),
          instructions,
          False,
          no_summary,
        )
      let built_stored =
        provider_request.build(
          model,
          None,
          state.kernel,
          types.any_images,
          prompt,
          stored_entries,
          prepared_stored,
          result_view.fresh(),
        )
      assert compaction.fingerprint(built_live.request.input)
        == compaction.fingerprint(built_stored.request.input)
        as "property 1: a turn's request differs from a fresh read"
      assert built_live.prefix.replaced == built_stored.prefix.replaced
        as "property 1: the replaced count differs from a fresh read"
      check_times(built_live, prepared_live, live_entries, stored_entries)
      case state.last, state.changed {
        Some(previous), False -> {
          let current = built_live.request.input
          let count = list.length(previous)
          assert list.length(current) >= count
            && compaction.fingerprint(list.take(current, count))
            == compaction.fingerprint(previous)
            as "property 2: a request without a fold or switch is not a prefix of the next"
        }
        _, _ -> Nil
      }
      State(
        ..state,
        rendered: built_live.rendered,
        last: Some(built_live.request.input),
        changed: False,
      )
    }
  }
}

/// Every history row still in the request carries its own row's time: tool
/// results by call id, and the verbatim tail from its end.
fn check_times(
  built: provider_request.Built,
  prepared: compaction.Prepared,
  live: List(transcript.Entry),
  stored: List(transcript.Entry),
) -> Nil {
  let results =
    list.filter_map(stored, fn(entry) {
      case entry.input {
        types.ToolOutput(id, _, _) -> Ok(#(id, entry.timestamp))
        _ -> Error(Nil)
      }
    })
  list.each(built.request.input, fn(input) {
    case input {
      types.ToolOutput(id, text, _) -> {
        let assert Ok(#(_, Some(timestamp))) =
          list.find(results, fn(result) { result.0 == id })
          as "a tool result in the request has a history row with a time"
        assert string.contains(text, albedo_clock.utc_iso(timestamp))
          as "a tool result carries its own row's time"
      }
      _ -> Nil
    }
  })
  check_tail(
    list.reverse(built.sent),
    list.reverse(prepared.inputs),
    list.reverse(live),
  )
}

fn check_tail(
  sent: List(transcript.Entry),
  kept: List(types.Input),
  live: List(transcript.Entry),
) -> Nil {
  case sent, kept, live {
    [entry, ..sent], [input, ..kept], [source, ..live] ->
      case compaction.same_input(source.input, input) {
        True -> {
          assert entry.timestamp == source.timestamp
            as "a history row carries its own row's time"
          check_tail(sent, kept, live)
        }
        False -> Nil
      }
    _, _, _ -> Nil
  }
}

fn reply_chat(
  text: String,
  calls: List(#(String, String)),
) -> types.ReplayItem {
  let tool_calls =
    list.map(calls, fn(item) {
      let #(id, name) = item
      json.object([
        #("id", json.string(id)),
        #("type", json.string("function")),
        #(
          "function",
          json.object([
            #("name", json.string(name)),
            #("arguments", json.string(arguments(name))),
          ]),
        ),
      ])
    })
  let fields = case calls {
    [] -> [#("role", json.string("assistant")), #("content", json.string(text))]
    _ -> [
      #("role", json.string("assistant")),
      #("content", json.string(text)),
      #("tool_calls", json.preprocessed_array(tool_calls)),
    ]
  }
  let assert Ok(value) =
    json.parse(json.to_string(json.object(fields)), decode.dynamic)
  types.replay_item(types.ChatCompletions, value)
}

fn reply_responses(
  text: String,
  calls: List(#(String, String)),
  reasoning: Option(String),
  number: Int,
) -> List(types.ReplayItem) {
  let label = int.to_string(number)
  let thoughts = case reasoning {
    None -> []
    Some(think) -> [
      response_item(
        json.object([
          #("type", json.string("reasoning")),
          #("id", json.string("rs_" <> label)),
          #(
            "summary",
            json.preprocessed_array([
              json.object([
                #("type", json.string("summary_text")),
                #("text", json.string(think)),
              ]),
            ]),
          ),
        ]),
      ),
    ]
  }
  let message =
    response_item(
      json.object([
        #("type", json.string("message")),
        #("id", json.string("msg_" <> label)),
        #("role", json.string("assistant")),
        #(
          "content",
          json.preprocessed_array([
            json.object([
              #("type", json.string("output_text")),
              #("text", json.string(text)),
            ]),
          ]),
        ),
      ]),
    )
  let tool_calls =
    list.map(calls, fn(item) {
      let #(id, name) = item
      response_item(
        json.object([
          #("type", json.string("function_call")),
          #("id", json.string("fc_" <> id)),
          #("call_id", json.string(id)),
          #("name", json.string(name)),
          #("arguments", json.string(arguments(name))),
        ]),
      )
    })
  list.flatten([thoughts, [message], tool_calls])
}

fn response_item(body: json.Json) -> types.ReplayItem {
  let assert Ok(value) = json.parse(json.to_string(body), decode.dynamic)
  types.replay_item(types.Responses, value)
}

fn arguments(name: String) -> String {
  case name {
    "python" -> "{\"code\":\"print(1)\"}"
    _ -> "{}"
  }
}

fn output(name: String, text: String) -> String {
  case name {
    "python" ->
      json.to_string(
        json.object([
          #("cell_id", json.string("cell")),
          #("status", json.string("ok")),
          #("duration", json.null()),
          #("output", json.string(text)),
          #("value", json.string("")),
          #("truncated", json.bool(False)),
        ]),
      )
    _ -> text
  }
}

fn pictures(count: Int, offset: Int) -> List(types.Image) {
  list.repeat(Nil, count)
  |> list.index_map(fn(_, index) { picture(offset + index) })
}

fn picture(index: Int) -> types.Image {
  let #(payload, width, height, bytes) = case index % 3 {
    0 -> #("iVBORw0KGgo=", 2, 2, 8)
    1 -> #("aGVsbG8=", 1, 1, 5)
    _ -> #("aGVsbG8h", 1, 1, 6)
  }
  let assert Ok(image) = types.image("image/png", payload, width, height, bytes)
  image
}

fn text() -> Generator(String) {
  qcheck.bounded_int(0, 2) |> qcheck.map(int.to_string)
}

fn optional_text() -> Generator(Option(String)) {
  qcheck.from_generators(qcheck.return(None), [qcheck.map(text(), Some)])
}

fn optional_wire() -> Generator(Option(Wire)) {
  qcheck.from_generators(qcheck.return(None), [
    qcheck.return(Some(ChatWire)),
    qcheck.return(Some(ResponsesWire)),
  ])
}

fn call() -> Generator(Call) {
  let name =
    qcheck.bounded_int(0, 1)
    |> qcheck.map(fn(n) {
      case n {
        0 -> "python"
        _ -> "other"
      }
    })
  qcheck.map2(name, qcheck.bounded_int(0, 2), Call)
}

fn calls() -> Generator(List(Call)) {
  qcheck.generic_list(call(), qcheck.bounded_int(0, 3))
}

fn step_event() -> Generator(Event) {
  use said <- qcheck.bind(text())
  use tool_calls <- qcheck.bind(calls())
  use added <- qcheck.bind(optional_text())
  use steering <- qcheck.bind(optional_text())
  use reasoning <- qcheck.bind(optional_text())
  case tool_calls, added, steering {
    [], None, None ->
      qcheck.map(text(), fn(steer) {
        Step(said, [], None, Some(steer), reasoning)
      })
    _, _, _ -> qcheck.return(Step(said, tool_calls, added, steering, reasoning))
  }
}

fn event_choices() -> List(#(Int, Generator(Event))) {
  [
    #(2, qcheck.map(text(), User)),
    #(2, qcheck.map(optional_wire(), Reload)),
    #(4, step_event()),
    #(2, qcheck.return(Fold)),
  ]
}

fn events() -> Generator(List(Event)) {
  qcheck.map2(
    text(),
    albedo_property.sequence(event_choices(), 0, 7),
    fn(first, rest) { [User(first), ..rest] },
  )
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer() -> Int
