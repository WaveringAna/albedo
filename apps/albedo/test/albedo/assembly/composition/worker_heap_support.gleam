//// Forces a compaction whose context holds a large term only in the callbacks
//// no summarizer worker needs, and records the heap of each process that
//// asks for a summary. Spawning a worker copies everything its closure
//// captures, so one that captured the whole context holds the term too.

import albedo/runtime
import albedo_model as types
import albedo_model/size
import albedo_sdk/compaction
import albedo_sdk/transcript
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid}
import gleam/int
import gleam/list
import gleam/option.{None, Some}

const ballast_items = 80_000

/// The heap words of the large term: a list cell is two. A process with a
/// copy of it has at least this many.
pub const ballast_words = 160_000

/// One summarizer call: whether a process other than the compaction's own
/// made it, the heap words that process had, and what it asked.
pub type Call {
  Call(in_worker: Bool, heap_words: Int, request: compaction.SummaryRequest)
}

/// The summarizer calls of a forced compaction of `history`, each answered
/// with `answer`, in the order they arrived.
pub fn calls(
  host: runtime.Runtime,
  opened: runtime.Session,
  session: String,
  history: List(types.Input),
  answer: String,
) -> List(Call) {
  let ballast = int.range(ballast_items, 0, [], list.prepend)
  let estimated =
    compaction.estimated_sizing(size.Route("", "model", size.by_bytes), "", [])
  let sizing =
    compaction.Sizing(..estimated, request: fn(rows) {
      let assert [_, ..] = ballast
      estimated.request(rows)
    })
  let caller = process.self()
  let asked = process.new_subject()
  let assert Ok(_) =
    runtime.prepare_view_scoped(
      host,
      runtime.prepared(opened),
      "model",
      "model",
      None,
      "",
      fn(request) {
        let asker = process.self()
        let words = process_info(asker, atom.create("total_heap_size")).1
        process.send(asked, Call(asker != caller, words, request))
        Ok(compaction.Summary(answer, False, None))
      },
      list.index_map(history, fn(input, index) {
        transcript.Entry(
          input,
          None,
          None,
          None,
          Some(transcript.SourceRef(session, index + 1)),
          None,
          True,
        )
      }),
      True,
      fn(_) { Nil },
      fn(rows) {
        let assert [_, ..] = ballast
        compaction.unprojected(rows)
      },
      // Never replayable: the ballast is not empty.
      fn() { ballast == [] },
      Some(sizing),
      compaction.prepare,
    )
  drain(asked, [])
}

fn drain(asked: process.Subject(Call), seen: List(Call)) -> List(Call) {
  case process.receive(asked, 0) {
    Ok(call) -> drain(asked, [call, ..seen])
    Error(Nil) -> list.reverse(seen)
  }
}

@external(erlang, "erlang", "process_info")
fn process_info(pid: Pid, item: Atom) -> #(Atom, Int)
