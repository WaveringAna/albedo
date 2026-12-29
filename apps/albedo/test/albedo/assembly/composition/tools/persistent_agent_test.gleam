//// A persistent-agent merge reads one level below the memories it joins:
//// the rows written memories were formed from, or the memories a level of
//// consolidated ones was made from, and the memories themselves only when
//// that lower level is mixed or would not fit one summarizer request.

import albedo/assembly/composition/extensions
import albedo/assembly/composition/worker_heap_support
import albedo/records/history/conversation
import albedo/records/storage/sessions/family as core_family
import albedo/runtime
import albedo_ext_lcm/memory
import albedo_ext_persistent_agent
import albedo_lcm/graph
import albedo_model as types
import albedo_model/size
import albedo_sdk/compaction
import albedo_sdk/compaction/row
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/transcript
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string

const session = "persistent-test"

/// Past the default `memoryTokens`, so four of them consolidate.
fn big(label: String) -> String {
  label <> " " <> string.repeat("memory ", 12_000)
}

/// A host running persistent-agent, with `exchanges` user and assistant
/// rows committed to its open session, and those rows as history.
fn started(
  exchanges: Int,
  said: fn(Int) -> String,
) -> #(runtime.Runtime, runtime.Session, List(types.Input)) {
  // Only settled sizes start a consolidation: teach the route the provider
  // counts what the crude measure does.
  let request =
    types.Request(
      "model",
      Some(""),
      [types.User("abcd")],
      [],
      None,
      types.defaults,
    )
  list.each([1, 2, 3], fn(_) {
    size.observe(size.Route("", "model", size.by_bytes), 13, request)
  })
  let assert Ok(host) =
    runtime.start_with_config(
      ":memory:",
      extensions.Config(
        [memory.extension(), albedo_ext_persistent_agent.extension()],
        [
          "lcm-memory",
          "persistent-agent",
        ],
      ),
    )
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = core_family.initialise(ledger)
  let assert Ok(_) =
    conversation.create(
      ledger,
      session_info.Info(
        session,
        "new session",
        "/tmp",
        "provider",
        "model",
        types.Responses,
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
  let assert Ok(opened) = runtime.open_session(host, session, "/tmp")
  let history =
    list.flat_map(upto(exchanges), fn(n) {
      [types.User(said(n)), types.Assistant("answer " <> int.to_string(n))]
    })
  let assert Ok(_) =
    conversation.commit_from(
      ledger,
      session,
      history,
      session_info.Idle,
      Some("provider"),
    )
  #(host, opened, history)
}

/// Commits `exchanges` user and assistant rows, lets `build` save the
/// graph over them, compacts, and answers each request the merges sent.
fn merges(
  exchanges: Int,
  said: fn(Int) -> String,
  build: fn(storage.Storage, List(transcript.SourcedEntry)) -> Nil,
) -> List(compaction.SummaryRequest) {
  let #(host, opened, history) = started(exchanges, said)
  let ledger = runtime.ledger(host)
  let assert Ok(rows) = conversation.load_sources(ledger, session)
  build(storage.new(ledger, "lcm-memory", graph.tables), rows)
  let asked = process.new_subject()
  let assert Ok(_) =
    runtime.compact_history_scoped(
      host,
      runtime.prepared(opened),
      "model",
      "model",
      "",
      fn(request) {
        process.send(asked, request)
        Ok(compaction.Summary("merged", False, None))
      },
      history,
    )
  runtime.stop(host)
  drain(asked, [])
}

/// 1 through `n`.
fn upto(n: Int) -> List(Int) {
  int.range(n, 0, [], list.prepend)
}

fn drain(
  asked: process.Subject(compaction.SummaryRequest),
  seen: List(compaction.SummaryRequest),
) -> List(compaction.SummaryRequest) {
  case process.receive(asked, 0) {
    Ok(request) -> drain(asked, [request, ..seen])
    Error(Nil) -> list.reverse(seen)
  }
}

/// A written memory of each exchange's two rows, its text `big` and labelled.
fn leaves(
  handle: storage.Storage,
  rows: List(transcript.SourcedEntry),
  label: fn(Int) -> String,
) -> List(graph.Node) {
  leaves_as(handle, rows, graph.memory_voice, label)
}

/// `leaves`, written in `voice`.
fn leaves_as(
  handle: storage.Storage,
  rows: List(transcript.SourcedEntry),
  voice: String,
  label: fn(Int) -> String,
) -> List(graph.Node) {
  let leaves =
    list.sized_chunk(rows, 2)
    |> list.index_map(fn(pair, index) {
      let assert [first, last] = pair
      graph.Leaf(
        first.source.seq,
        last.source.seq,
        label(index + 1),
        False,
        None,
      )
    })
  let assert Ok(_) = graph.save_leaves_as(handle, session, leaves, voice)
  let assert Ok(frontier) = graph.frontier(handle, session)
  frontier
}

fn text(request: compaction.SummaryRequest) -> String {
  list.map(request.evicted, fn(item) {
    case row.input(item) {
      types.User(value) | types.Assistant(value) -> value
      _ -> ""
    }
  })
  |> string.join("\n")
}

pub fn written_memories_merge_from_their_rows_test() -> Nil {
  let assert [request] =
    merges(4, fn(n) { "said " <> int.to_string(n) }, fn(handle, rows) {
      leaves(handle, rows, fn(n) { big("leaf " <> int.to_string(n)) })
      Nil
    })
  assert string.starts_with(
    request.instructions,
    "This is the conversation itself",
  )
  assert string.contains(text(request), "said 1")
  assert string.contains(text(request), "said 4")
  assert !string.contains(text(request), "leaf 1")
}

pub fn consolidated_memories_merge_from_the_memories_below_test() -> Nil {
  let assert [request] =
    merges(16, fn(n) { "said " <> int.to_string(n) }, fn(handle, rows) {
      leaves(handle, rows, fn(n) { "leaf " <> int.to_string(n) })
      |> list.sized_chunk(4)
      |> list.index_map(fn(children, index) {
        let assert Ok(_) =
          graph.save_parent_as(
            handle,
            session,
            children,
            big("parent " <> int.to_string(index + 1)),
            False,
            None,
            graph.memory_voice,
          )
      })
      Nil
    })
  assert string.starts_with(
    request.instructions,
    "These are your own earlier, more detailed memories",
  )
  // Every child in order, each after the note naming it, and none of the
  // memories it replaces.
  let remembered =
    list.map(request.evicted, fn(item) {
      let assert types.User(value) = row.input(item)
      let assert Ok(#(_, memory)) = string.split_once(value, "\n")
      memory
    })
  assert remembered == list.map(upto(16), fn(n) { "leaf " <> int.to_string(n) })
}

pub fn a_mixed_batch_merges_its_own_memories_test() -> Nil {
  let assert [request] =
    merges(5, fn(n) { "said " <> int.to_string(n) }, fn(handle, rows) {
      let assert [_, ..rest] =
        leaves(handle, rows, fn(n) { big(big("leaf " <> int.to_string(n))) })
      let assert Ok(_) =
        graph.save_parent_as(
          handle,
          session,
          rest,
          big(big("parent")),
          False,
          None,
          graph.memory_voice,
        )
      Nil
    })
  assert string.starts_with(request.instructions, "These are your own memories")
  assert string.contains(text(request), "leaf 1")
  assert string.contains(text(request), "parent")
  assert !string.contains(text(request), "said 1")
}

pub fn rows_past_one_request_merge_the_memories_themselves_test() -> Nil {
  let assert [request] =
    merges(
      4,
      fn(n) { int.to_string(n) <> string.repeat(" said", 100_000) },
      fn(handle, rows) {
        leaves(handle, rows, fn(n) { big("leaf " <> int.to_string(n)) })
        Nil
      },
    )
  assert string.starts_with(request.instructions, "These are your own memories")
  assert string.contains(text(request), "leaf 4")
}

/// The summarizer calls of a forced compaction over four exchanges, each
/// under a memory in `voice`, whose context holds a term no worker needs.
fn laden(
  voice: String,
  label: fn(Int) -> String,
) -> List(worker_heap_support.Call) {
  let #(host, opened, history) =
    started(4, fn(n) { "said " <> int.to_string(n) })
  let ledger = runtime.ledger(host)
  let assert Ok(rows) = conversation.load_sources(ledger, session)
  leaves_as(storage.new(ledger, "lcm-memory", graph.tables), rows, voice, label)
  let calls =
    worker_heap_support.calls(host, opened, session, history, "written")
  runtime.stop(host)
  calls
}

/// A merge worker once captured the whole compaction context, so each of the
/// merges running side by side held its own copy of the session's history.
pub fn a_merge_worker_copies_only_what_it_reads_test() -> Nil {
  let assert [call] =
    laden(graph.memory_voice, fn(n) { big("leaf " <> int.to_string(n)) })
  assert call.request.purpose == compaction.SummaryMerge
  assert string.contains(text(call.request), "said 1")
  assert string.contains(text(call.request), "said 4")
  assert call.in_worker
  assert call.heap_words < worker_heap_support.ballast_words
}

/// The same capture in the workers that re-form spec summaries.
pub fn a_reform_worker_copies_only_what_it_reads_test() -> Nil {
  let calls = laden(graph.spec_voice, fn(n) { "spec " <> int.to_string(n) })
  assert list.map(calls, fn(call) { text(call.request) })
    |> list.sort(string.compare)
    == list.map(upto(4), fn(n) {
      "said " <> int.to_string(n) <> "\nanswer " <> int.to_string(n)
    })
  list.each(calls, fn(call) {
    assert call.in_worker
    assert call.heap_words < worker_heap_support.ballast_words
  })
}

/// Sizing what a fold could take reads every row after the memories, so a
/// projection does it only for a request that reaches the fold.
pub fn only_a_request_over_the_fold_sizes_its_rows_test() -> Nil {
  let #(host, opened, history) =
    started(2, fn(n) { "said " <> int.to_string(n) })
  let project = fn(tokens) {
    let sized = process.new_subject()
    let estimated =
      compaction.estimated_sizing(
        size.Route("", "model", size.by_bytes),
        "",
        [],
      )
    let sizing =
      compaction.Sizing(
        ..estimated,
        request: fn(_) {
          size.total([size.Measured(tokens, size.ReportedUsage)])
        },
        rows: fn(rows) {
          process.send(sized, Nil)
          estimated.rows(rows)
        },
      )
    let assert Ok(prepared) =
      runtime.project_view_scoped(
        host,
        runtime.prepared(opened),
        "model",
        "model",
        None,
        "",
        list.index_map(history, fn(input, index) {
          transcript.Entry(
            input,
            None,
            None,
            None,
            Some(transcript.SourceRef("s", index + 1)),
            None,
            True,
          )
        }),
        Some(sizing),
        None,
      )
    let assert Some(observation) = prepared.observation
    #(observation.strategy, observation.status, count(sized, 0))
  }
  assert project(1) == #("persistent-agent", "not_needed", 0)
  // Past any foldTokens, with nothing before the verbatim tail to fold.
  assert project(20_000_000) == #("persistent-agent", "tail_holds_it", 1)
  runtime.stop(host)
}

fn count(sized: process.Subject(Nil), seen: Int) -> Int {
  case process.receive(sized, 0) {
    Ok(Nil) -> count(sized, seen + 1)
    Error(Nil) -> seen
  }
}
