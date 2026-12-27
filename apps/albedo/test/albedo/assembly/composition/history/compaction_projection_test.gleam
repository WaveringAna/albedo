//// Building a request must not change what the next one builds: every
//// strategy's projection reads its saved state and writes nothing, even when
//// the history no longer matches that state. Only a compaction writes. The
//// E2E harness cannot run a projection apart from the compaction that may
//// follow it, so it cannot tell a read from a write.

import albedo_sdk/session_info

import albedo/assembly/composition/extensions
import albedo/records/history/conversation
import albedo/runtime
import albedo/session/session_fixture
import albedo_ext_lcm/extension as lcm_extension
import albedo_ext_lcm/memory
import albedo_ext_notes/extension as notes
import albedo_ext_persistent_agent
import albedo_ext_rolling/extension as rolling_extension
import albedo_ext_snapcompact/extension as snapcompact
import albedo_lcm as lcm
import albedo_model as types
import albedo_rolling as rolling
import albedo_sdk/compaction
import albedo_sdk/extension
import albedo_sdk/store
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import sqlight

pub fn rolling_projection_writes_nothing_test() -> Nil {
  projections_write_nothing(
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

pub fn lcm_projection_writes_nothing_test() -> Nil {
  projections_write_nothing(
    [
      memory.extension(),
      lcm_extension.configured_extension(lcm.Config(Some(100_000), Some(90), 1)),
    ],
    ["lcm-memory", "coding-lcm"],
  )
}

pub fn snapcompact_projection_writes_nothing_test() -> Nil {
  projections_write_nothing([snapcompact.memory(), snapcompact.extension()], [
    "snapcompact-memory",
    "snapcompact",
  ])
}

pub fn requests_only_append_between_folds_test() -> Nil {
  requests_only_append(
    [
      rolling_extension.configured_extension(rolling.Config(
        Some(100_000),
        90,
        25,
      )),
      notes.extension(),
    ],
    ["rolling", "notes"],
  )
  requests_only_append(
    [
      memory.extension(),
      lcm_extension.configured_extension(lcm.Config(Some(100_000), Some(90), 1)),
    ],
    ["lcm-memory", "coding-lcm"],
  )
  requests_only_append(
    [memory.extension(), albedo_ext_persistent_agent.extension()],
    ["lcm-memory", "persistent-agent"],
  )
  requests_only_append([snapcompact.memory(), snapcompact.extension()], [
    "snapcompact-memory",
    "snapcompact",
  ])
}

/// Between two folds a request is the one before it and what came since: a
/// provider's cached prefix and a kept conversation both rest on it. The
/// defect is a strategy or notes layer that words its recap anew each time.
fn requests_only_append(
  installed: List(extension.Extension),
  enabled: List(String),
) -> Nil {
  let assert Ok(host) =
    runtime.start_with_config(":memory:", extensions.Config(installed, enabled))
  session_fixture.initialise(host)
  session_fixture.create(host, "appending", "/tmp")
  let ledger = runtime.ledger(host)
  let commit = fn(inputs) {
    let assert Ok(_) =
      conversation.commit_from(
        ledger,
        "appending",
        inputs,
        session_info.Idle,
        Some("provider"),
      )
    Nil
  }
  let history = conversation_of(["first", "second", "third", "fourth"])
  commit(history)
  let assert Ok(session) = runtime.open_session(host, "appending", "/tmp")
  let assert Ok(folded) =
    runtime.compact_history_scoped(
      host,
      runtime.prepared(session),
      "model",
      "model",
      "",
      fn(_) { Ok(compaction.Summary("summary of earlier work", False, None)) },
      history,
    )
  folded |> should.not_equal(history)
  let request = fn(history) {
    let assert Ok(inputs) =
      runtime.prepare_history_with(
        host,
        runtime.prepared(session),
        "model",
        "",
        fn(_) { Error(compaction.Failed("a projection must not summarize")) },
        history,
      )
    inputs
  }
  list.fold(["fifth", "sixth"], #(history, request(history)), fn(before, topic) {
    let added = conversation_of([topic])
    commit(added)
    let history = list.append(before.0, added)
    let after = request(history)
    after |> should.equal(list.append(before.1, added))
    #(history, after)
  })
  runtime.stop(host)
}

/// Compacts once, then prepares requests below the trigger: from the history
/// the compaction saw, and from a rewritten one its saved state no longer
/// matches. Neither may write.
fn projections_write_nothing(
  installed: List(extension.Extension),
  enabled: List(String),
) -> Nil {
  let assert Ok(host) =
    runtime.start_with_config(":memory:", extensions.Config(installed, enabled))
  session_fixture.initialise(host)
  session_fixture.create(host, "projection", "/tmp")
  let ledger = runtime.ledger(host)
  let history = conversation_of(["first", "second", "third", "fourth"])
  let assert Ok(_) =
    conversation.commit_from(
      ledger,
      "projection",
      history,
      session_info.Idle,
      Some("provider"),
    )
  let assert Ok(session) = runtime.open_session(host, "projection", "/tmp")
  let assert Ok(_) =
    runtime.compact_history_scoped(
      host,
      runtime.prepared(session),
      "model",
      "model",
      "",
      fn(_) { Ok(compaction.Summary("summary of earlier work", False, None)) },
      history,
    )
  let prepare = fn(history) {
    let before = changes(ledger)
    let assert Ok(inputs) =
      runtime.prepare_history_with(
        host,
        runtime.prepared(session),
        "model",
        "",
        fn(_) { Error(compaction.Failed("a projection must not summarize")) },
        history,
      )
    changes(ledger) |> should.equal(before)
    inputs
  }
  // The saved compaction stands in for the start of the history it covers.
  prepare(history) |> should.not_equal(history)
  prepare(conversation_of(["rewritten", "second", "third", "fourth"]))
  runtime.stop(host)
}

fn conversation_of(topics: List(String)) -> List(types.Input) {
  list.flat_map(topics, fn(topic) {
    [
      types.User(topic <> " " <> string.repeat("q", 4000)),
      types.Assistant(topic <> " answer " <> string.repeat("a", 4000)),
    ]
  })
}

/// Rows the store's one connection has changed since it opened.
fn changes(ledger: store.Store) -> Int {
  let assert Ok([count]) =
    store.query(ledger, fn(db) {
      sqlight.query(
        "SELECT total_changes()",
        db,
        [],
        decode.field(0, decode.int, decode.success),
      )
    })
  count
}
