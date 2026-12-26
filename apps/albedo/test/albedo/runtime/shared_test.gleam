//// A shared value must cost nothing to capture or send, and a released
//// handle must fail loudly rather than answer a stale value; neither shows
//// through the daemon's behaviour until memory or a wrong catalog does.

import albedo/runtime/catalog
import albedo/runtime/copy_support
import albedo/runtime/observation
import albedo/runtime/shared
import albedo/runtime/state.{Desired}
import albedo_protect
import gleam/int
import gleam/list
import gleam/string
import gleeunit/should

pub fn captured_shared_value_copies_nothing_test() -> Nil {
  let baseline = copy_support.captured_words(Nil)
  // Built at runtime: a string literal would already be one.
  let value =
    list.repeat(Nil, 20_000) |> list.index_map(fn(_, n) { int.to_string(n) })
  should.be_true(copy_support.captured_words(value) > baseline + 60_000)
  let handle = shared.publish(value)
  let read = shared.read(handle)
  read |> should.equal(value)
  copy_support.captured_words(read) |> should.equal(baseline)
  // A selection over a shared list copies its cells, never its elements.
  should.be_true(
    copy_support.captured_words(list.take(read, 10_000)) < baseline + 30_000,
  )
  shared.release(handle)
}

pub fn reading_a_released_handle_panics_test() -> Nil {
  let handle = shared.publish("gone")
  shared.release(handle)
  let assert Error(reason) =
    albedo_protect.attempt(fn() { shared.read(handle) })
  should.be_true(string.contains(reason, "shared value was released"))
}

/// A worker's discovery arrives as a copy. The runtime keeps the equal one it
/// already holds, so another session on the same inputs adds no snapshot.
pub fn equal_discoveries_are_held_once_test() -> Nil {
  let discovery = fn(inputs) {
    let found =
      list.repeat(Nil, 2000) |> list.index_map(fn(_, n) { int.to_string(n) })
    Desired(inputs, "saved", catalog.Snapshot("/work", "r1", [], found, "b"))
  }
  let held = discovery("same")
  let arrived = discovery("same")
  let alone = copy_support.held_words(held)
  should.be_true(copy_support.held_words(#(held, arrived)) > alone + 4000)
  let kept = observation.shared_basis([discovery("other"), held], arrived)
  kept |> should.equal(arrived)
  should.be_true(copy_support.held_words(#(held, kept)) < alone + 10)
  // Different inputs are another discovery, kept as it arrived.
  let other = discovery("changed")
  observation.shared_basis([held], other) |> should.equal(other)
}
