//// Legacy cursor migration, chunked summaries, and image accounting are costly
//// or impossible to drive reliably through the shared E2E daemon.

import albedo/assembly/composition/extensions
import albedo/assembly/composition/tool_step_support as tool_step
import albedo/runtime
import albedo/session/session_fixture
import albedo_ext_rolling/extension as rolling_extension
import albedo_model as types
import albedo_model/size
import albedo_rolling as rolling
import albedo_sdk/compaction
import albedo_sdk/store
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleeunit/should
import sqlight

fn host(config: rolling.Config) -> #(runtime.Runtime, runtime.Session) {
  let installed = [rolling_extension.configured_extension(config)]
  let assert Ok(host) =
    runtime.start_with_config(
      ":memory:",
      extensions.Config(installed, ["rolling"]),
    )
  session_fixture.initialise(host)
  session_fixture.create(host, "rolling-test", "/tmp")
  let assert Ok(session) = runtime.open_session(host, "rolling-test", "/tmp")
  #(host, session)
}

fn long_history() -> List(types.Input) {
  [
    types.User("u1 " <> string.repeat("a", 380)),
    types.Assistant("a1 " <> string.repeat("b", 380)),
    types.User("u2 " <> string.repeat("c", 380)),
    types.Assistant("a2 " <> string.repeat("d", 380)),
    types.User("u3 " <> string.repeat("e", 380)),
    types.Assistant("a3 " <> string.repeat("f", 380)),
  ]
}

/// A row saved before cuts counted user messages validates the old way, by
/// item count under its source. A projection only reads it; the next
/// compaction saves the portable form in its place.
pub fn legacy_item_count_state_resumes_and_compaction_upgrades_it_test() -> Nil {
  let #(host, session) = host(rolling.Config(Some(10_000), 90, 25))
  let history = long_history()
  let ledger = runtime.ledger(host)
  let assert Ok(_) =
    store.query(ledger, fn(db) {
      sqlight.query(
        "INSERT INTO rolling_compaction_state(session,summary,cutoff_count,source_hash) VALUES(?,?,?,?)",
        db,
        [
          sqlight.text("rolling-test"),
          sqlight.text("legacy facts"),
          sqlight.int(4),
          sqlight.text(
            compaction.fingerprint(#("model-a", list.take(history, 4))),
          ),
        ],
        decode.dynamic,
      )
    })
  let assert Ok([types.User(summary), _, ..tail]) =
    runtime.prepare_history_with(
      host,
      runtime.prepared(session),
      "model-a",
      "",
      fn(_) { Error(compaction.Failed("must not summarize")) },
      history,
    )
  string.contains(summary, "legacy facts") |> should.be_true
  tail |> should.equal(list.drop(history, 4))
  let assert Ok([#(4, legacy)]) = saved_cut(ledger)
  string.starts_with(legacy, "users:") |> should.be_false
  let longer =
    list.append(history, [
      types.User("u4 " <> string.repeat("g", 380)),
      types.Assistant("a4 " <> string.repeat("h", 380)),
    ])
  let assert Ok(_) =
    runtime.compact_history_scoped(
      host,
      runtime.prepared(session),
      "model-a",
      "model-a",
      "",
      fn(request: compaction.SummaryRequest) {
        request.previous |> should.equal(Some("legacy facts"))
        Ok(compaction.Summary("folded facts", False, None))
      },
      longer,
    )
  let assert Ok([#(3, cut_hash)]) = saved_cut(ledger)
  string.starts_with(cut_hash, "users:") |> should.be_true
  runtime.stop(host)
}

fn saved_cut(ledger: store.Store) -> Result(List(#(Int, String)), String) {
  store.query(ledger, fn(db) {
    sqlight.query(
      "SELECT cutoff_count,source_hash FROM rolling_compaction_state",
      db,
      [],
      {
        use users <- decode.field(0, decode.int)
        use hash <- decode.field(1, decode.string)
        decode.success(#(users, hash))
      },
    )
    |> result.map_error(string.inspect)
  })
}

/// A long eviction folds into the summary chunk by chunk, each request under
/// half the window, carrying the summary forward.
pub fn long_eviction_summarizes_in_chunks_test() -> Nil {
  let #(host, session) = host(rolling.Config(Some(2000), 90, 25))
  let task = types.User(string.repeat("word ", 100))
  let steps =
    [1, 2, 3, 4, 5, 6]
    |> list.flat_map(fn(index) { tool_step.step(int.to_string(index), 1600) })
  let history = [task, ..steps]
  let requests = process.new_subject()
  let assert Ok([types.User(_), kept, ..tail]) =
    runtime.compact_history_scoped(
      host,
      runtime.prepared(session),
      "model-a",
      "model-a",
      "",
      fn(request: compaction.SummaryRequest) {
        process.send(requests, request)
        Ok(compaction.Summary(
          "after " <> int.to_string(list.length(request.evicted)),
          False,
          None,
        ))
      },
      history,
    )
  assert kept == task
  assert tail == tool_step.step("6", 1600)
  let assert Ok(compaction.SummaryRequest(
    _,
    None,
    first,
    limit,
    instructions,
    _,
    compaction.HistorySummary,
  )) = process.receive(requests, 0)
  assert limit == 16_000
  assert string.contains(instructions, "200 tokens")
  let assert Ok(compaction.SummaryRequest(
    _,
    Some(previous),
    _,
    _,
    _,
    _,
    compaction.HistorySummary,
  )) = process.receive(requests, 0)
  previous |> should.equal("after " <> int.to_string(list.length(first)))
  let sizing =
    compaction.estimated_sizing(
      size.Route("", "model-a", size.by_bytes),
      "",
      [],
    )
  should.be_true(
    size.total_tokens(
      size.total(compaction.size_inputs(sizing, compaction.row_inputs(first))),
    )
    <= 1000,
  )
  runtime.stop(host)
}

pub fn image_estimate_uses_dimensions_not_base64_transport_size_test() -> Nil {
  let payload = string.repeat("A", 5 * 1024 * 1024)
  let assert Ok(image) =
    types.image("image/png", payload, 1024, 1024, 3 * 1024 * 1024)
  let input = types.UserImage("inspect", [image])
  let transport_includes_payload =
    compaction.input_bytes(input) > 5 * 1024 * 1024
  transport_includes_payload |> should.equal(True)
  let estimate_excludes_payload =
    size.tokens(size.estimate(size.Route("", "model", size.by_bytes), [input]))
    < 2000
  estimate_excludes_payload |> should.equal(True)
}
