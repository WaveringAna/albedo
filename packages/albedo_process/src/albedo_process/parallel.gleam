//// Independent calls run side by side, each in its own linked process: a
//// caller that is stopped stops its workers with it, and a crash in one
//// worker is that item's error, not the caller's. A map started inside a
//// worker runs its items one at a time, so fan-outs that nest never put
//// more calls in flight than the outer limit.
////
//// A worker is a new process, so it starts without the caller's process
//// dictionary. `map_carrying` takes a `carry` that captures what the calls
//// need of it, such as an outbound route, in the caller and sets it again
//// around each call.

import albedo_process/flag
import albedo_protect
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list

/// `run` over `items` with at most `limit` running at once, answered in the
/// items' order whatever order they finish in.
pub fn map(
  items: List(a),
  limit: Int,
  run: fn(a) -> Result(b, String),
) -> List(Result(b, String)) {
  map_carrying(items, limit, fn(call) { call }, run)
}

/// `map`, with each call of `run` wrapped by `carry`. `carry` runs in the
/// calling process, so it can capture the caller's context, and the function
/// it returns runs in the worker. A wrapper such as
/// `fn(call) { let value = read(); fn() { with(value, call) } }` keeps
/// `value` for every call.
pub fn map_carrying(
  items: List(a),
  limit: Int,
  carry: fn(fn() -> Result(b, String)) -> fn() -> Result(b, String),
  run: fn(a) -> Result(b, String),
) -> List(Result(b, String)) {
  map_calls(items, limit, fn(item) { carry(fn() { run(item) }) })
}

/// Prepares each call in the caller when a worker slot opens. Only the
/// returned function is copied to the worker. A preparation failure belongs
/// to that item, just like a failure in the worker.
pub fn map_prepared(
  items: List(a),
  limit: Int,
  prepare: fn(a) -> Result(fn() -> Result(b, String), String),
) -> List(Result(b, String)) {
  map_calls(items, limit, fn(item) {
    case albedo_protect.guarded(fn() { prepare(item) }) {
      Ok(run) -> run
      Error(reason) -> fn() { Error(reason) }
    }
  })
}

fn map_calls(
  items: List(a),
  limit: Int,
  call: fn(a) -> fn() -> Result(b, String),
) -> List(Result(b, String)) {
  case in_worker() {
    True -> list.map(items, fn(item) { albedo_protect.guarded(call(item)) })
    False -> {
      let answers = process.new_subject()
      let #(first, waiting) =
        items
        |> list.index_map(fn(item, index) { #(index, item) })
        |> list.split(int.max(1, limit))
      list.each(first, start(answers, call, _))
      collect(answers, call, waiting, list.length(items), dict.new())
    }
  }
}

/// Starts one item's worker. `call` builds the item's call here, in the
/// caller, and the worker runs it.
fn start(
  answers: Subject(#(Int, Result(b, String))),
  call: fn(a) -> fn() -> Result(b, String),
  entry: #(Int, a),
) -> Nil {
  let #(index, item) = entry
  let run = call(item)
  process.spawn(fn() {
    flag.set(ParallelWorker)
    process.send(answers, #(index, albedo_protect.guarded(run)))
  })
  Nil
}

/// Waits for every answer, starting the next waiting item as each one
/// arrives. A worker either answers or takes the caller down with it
/// through the link, so the wait cannot outlive its workers.
fn collect(
  answers: Subject(#(Int, Result(b, String))),
  call: fn(a) -> fn() -> Result(b, String),
  waiting: List(#(Int, a)),
  remaining: Int,
  done: Dict(Int, Result(b, String)),
) -> List(Result(b, String)) {
  case remaining {
    0 ->
      done
      |> dict.to_list
      |> list.sort(fn(left, right) { int.compare(left.0, right.0) })
      |> list.map(fn(entry) { entry.1 })
    _ -> {
      let #(index, answer) = process.receive_forever(answers)
      let waiting = case waiting {
        [next, ..rest] -> {
          start(answers, call, next)
          rest
        }
        [] -> []
      }
      collect(
        answers,
        call,
        waiting,
        remaining - 1,
        dict.insert(done, index, answer),
      )
    }
  }
}

/// Marks a worker's process dictionary, so a map inside it runs serially.
type WorkerFlag {
  ParallelWorker
}

fn in_worker() -> Bool {
  flag.is_set(ParallelWorker)
}
