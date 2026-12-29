//// How many calls run at once, the order their answers come back in, what a
//// nested map does, and which process a carry captures in are scheduling
//// properties no HTTP test can pin.

import albedo_process/parallel
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import gleeunit/should

type Count {
  Enter
  Leave
  WaitFor(Int, Subject(Nil))
  Hold(Subject(Nil))
  ReleaseAll
  Peak(Subject(Int))
}

/// A process counting the workers inside at once, and the most there were.
fn counter() -> Subject(Count) {
  let ready = process.new_subject()
  process.spawn_unlinked(fn() {
    let inbox = process.new_subject()
    process.send(ready, inbox)
    count(inbox, 0, 0, [], [])
  })
  let assert Ok(inbox) = process.receive(ready, 10_000)
  inbox
}

fn wake_waiters(
  inside: Int,
  waiters: List(#(Int, Subject(Nil))),
) -> List(#(Int, Subject(Nil))) {
  list.filter(waiters, fn(waiter) {
    case inside >= waiter.0 {
      True -> {
        process.send(waiter.1, Nil)
        False
      }
      False -> True
    }
  })
}

fn count(
  inbox: Subject(Count),
  inside: Int,
  peak: Int,
  waiters: List(#(Int, Subject(Nil))),
  held: List(Subject(Nil)),
) -> Nil {
  case process.receive_forever(inbox) {
    Enter -> {
      let next = inside + 1
      let remaining = wake_waiters(next, waiters)
      count(inbox, next, int.max(peak, next), remaining, held)
    }
    Leave -> count(inbox, inside - 1, peak, waiters, held)
    WaitFor(target, reply) ->
      case inside >= target {
        True -> {
          process.send(reply, Nil)
          count(inbox, inside, peak, waiters, held)
        }
        False -> count(inbox, inside, peak, [#(target, reply), ..waiters], held)
      }
    Hold(reply) -> count(inbox, inside, peak, waiters, [reply, ..held])
    ReleaseAll -> {
      list.each(held, process.send(_, Nil))
      count(inbox, inside, peak, waiters, [])
    }
    // The last question a test asks; the counter ends with it.
    Peak(reply) -> process.send(reply, peak)
  }
}

fn ask(counter: Subject(Count), question: fn(Subject(Int)) -> Count) -> Int {
  let reply = process.new_subject()
  process.send(counter, question(reply))
  let assert Ok(answer) = process.receive(reply, 10_000)
  answer
}

/// Waits until `others` workers are inside with this one, which only
/// happens if they run side by side.
fn together(counter: Subject(Count), others: Int) -> Result(Nil, String) {
  let reply = process.new_subject()
  process.send(counter, WaitFor(others, reply))
  case process.receive(reply, 2000) {
    Ok(Nil) -> Ok(Nil)
    Error(Nil) -> Error("the items never ran at once")
  }
}

pub fn items_up_to_the_limit_run_at_once_test() -> Nil {
  let counter = counter()
  parallel.map([1, 2, 3], 3, fn(item) {
    process.send(counter, Enter)
    use _ <- result.try(together(counter, 3))
    Ok(item)
  })
  |> should.equal([Ok(1), Ok(2), Ok(3)])
  let _ = ask(counter, Peak)
  Nil
}

pub fn no_more_than_the_limit_run_and_answers_keep_their_order_test() -> Nil {
  let counter = counter()
  // Items 1 and 2 hold until item 3 enters and releases them, so item 3
  // finishes before 1 and 2 while concurrency stays bounded at 3.
  let items = [1, 2, 3, 4, 5, 6, 7, 8]
  items
  |> parallel.map(3, fn(item) {
    process.send(counter, Enter)
    let _ = case item {
      1 | 2 -> {
        let release = process.new_subject()
        process.send(counter, Hold(release))
        process.receive(release, 2000)
      }
      3 -> {
        let _ = together(counter, 3)
        process.send(counter, ReleaseAll)
        Ok(Nil)
      }
      _ -> Ok(Nil)
    }
    process.send(counter, Leave)
    Ok(item)
  })
  |> should.equal(list.map(items, Ok))
  should.be_true(ask(counter, Peak) <= 3)
}

pub fn a_crash_is_its_own_items_error_test() -> Nil {
  let assert [Ok(1), Error(crash), Ok(3)] =
    parallel.map([1, 2, 3], 3, fn(item) {
      case item {
        2 -> panic as "the second item fails"
        _ -> Ok(item)
      }
    })
  should.be_true(string.contains(crash, "the second item fails"))
}

pub fn preparation_runs_in_the_caller_when_a_slot_opens_test() -> Nil {
  let owner = process.self()
  let finished = process.new_subject()
  let assert [Ok(True), Error(crash), Error("refused"), Ok(True)] =
    parallel.map_prepared([1, 2, 3, 4], 1, fn(item) {
      assert process.self() == owner
      case item {
        1 ->
          Ok(fn() {
            process.send(finished, Nil)
            Ok(process.self() != owner)
          })
        2 -> {
          assert process.receive(finished, 0) == Ok(Nil)
          panic as "preparation crashed"
        }
        3 -> Error("refused")
        _ -> Ok(fn() { Ok(process.self() != owner) })
      }
    })
  assert string.contains(crash, "preparation crashed")
}

pub fn a_map_inside_a_worker_runs_one_item_at_a_time_test() -> Nil {
  let counter = counter()
  parallel.map([1, 2], 2, fn(outer) {
    let worker = process.self()
    parallel.map([1, 2, 3], 3, fn(inner) {
      should.equal(process.self(), worker)
      process.send(counter, Enter)
      let _ = case inner {
        1 -> together(counter, 2)
        _ -> Ok(Nil)
      }
      process.send(counter, Leave)
      Ok(inner)
    })
    |> list.length
    |> fn(length) { Ok(outer * length) }
  })
  |> should.equal([Ok(3), Ok(6)])
  should.be_true(ask(counter, Peak) <= 2)
}

pub fn carry_captures_in_the_caller_and_wraps_each_call_test() -> Nil {
  let key = atom.create("parallel_test_context")
  let _ = put(key, "caller's")
  let carry = fn(call) {
    let captured = get(key)
    fn() {
      let _ = put(key, captured)
      call()
    }
  }
  parallel.map_carrying([1, 2, 3], 2, carry, fn(item) { Ok(#(item, get(key))) })
  |> should.equal([
    Ok(#(1, "caller's")),
    Ok(#(2, "caller's")),
    Ok(#(3, "caller's")),
  ])
  let _ = erase(key)
  Nil
}

@external(erlang, "erlang", "put")
fn put(key: Atom, value: String) -> Dynamic

@external(erlang, "erlang", "get")
fn get(key: Atom) -> String

@external(erlang, "erlang", "erase")
fn erase(key: Atom) -> Dynamic
