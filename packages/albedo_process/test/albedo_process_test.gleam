//// A callback's name must not print its closure's environment, which may
//// hold a secret.

import albedo_process
import albedo_process/internal/term
import gleam/bit_array
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/list
import gleam/result
import gleam/string
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn a_callback_name_leaves_out_its_environment_test() -> Nil {
  let secret = "sk-not-for-logs"
  let name = albedo_process.callback_name(fn() { secret })
  let assert "albedo_process_test:" <> _ = name
  let assert False = string.contains(name, secret)
  Nil
}

/// A sealed build decodes its extensions' closures before their modules load,
/// and `erlang:fun_info` has no name for such a closure until then.
pub fn a_callback_whose_module_is_not_loaded_is_named_by_its_arity_test() -> Nil {
  let encoded = term_to_binary(fn(value: Int) { value })
  // The test module's name, swapped for one of the same length.
  let assert Ok(#(before, after)) =
    split_once(encoded, <<"albedo_process_test">>, 0)
  let callback: fn(Int) -> Int =
    binary_to_term(bit_array.concat([before, <<"albedo_process_gone">>, after]))
  assert albedo_process.callback_name(callback) == "albedo_process_gone:fun/1"
}

/// `bytes` split around the first `needle` at or after `offset`.
fn split_once(
  bytes: BitArray,
  needle: BitArray,
  offset: Int,
) -> Result(#(BitArray, BitArray), Nil) {
  let size = bit_array.byte_size(needle)
  let total = bit_array.byte_size(bytes)
  use candidate <- result.try(bit_array.slice(bytes, offset, size))
  case candidate == needle {
    True -> {
      let assert Ok(before) = bit_array.slice(bytes, 0, offset)
      let assert Ok(after) =
        bit_array.slice(bytes, offset + size, total - offset - size)
      Ok(#(before, after))
    }
    False -> split_once(bytes, needle, offset + 1)
  }
}

@external(erlang, "erlang", "term_to_binary")
fn term_to_binary(term: term) -> BitArray

@external(erlang, "erlang", "binary_to_term")
fn binary_to_term(bytes: BitArray) -> term

pub fn decode_pid_accepts_pids_and_rejects_other_terms_test() -> Nil {
  let self = process.self()
  assert albedo_process.decode_pid(term.to_dynamic(self)) == Ok(self)
  assert albedo_process.decode_pid(atom.to_dynamic(atom.create("undefined")))
    == Error(Nil)
  assert albedo_process.decode_pid(dynamic.int(42)) == Error(Nil)
  assert decode.run(term.to_dynamic(self), albedo_process.pid_decoder())
    == Ok(self)
  let assert Error(_) =
    decode.run(dynamic.string("not a pid"), albedo_process.pid_decoder())
  Nil
}

pub fn unique_integer_helpers_preserve_uniqueness_sign_and_order_test() -> Nil {
  let first = albedo_process.unique_integer()
  let second = albedo_process.unique_integer()
  assert first != second

  let pos_first = albedo_process.unique_positive_integer()
  let pos_second = albedo_process.unique_positive_integer()
  assert pos_first > 0
  assert pos_second > 0
  assert pos_first != pos_second

  let mono_first = albedo_process.unique_monotonic_positive_integer()
  let mono_second = albedo_process.unique_monotonic_positive_integer()
  let mono_third = albedo_process.unique_monotonic_positive_integer()
  assert mono_first > 0
  assert mono_second > mono_first
  assert mono_third > mono_second
}

pub fn start_linked_worker_completes_handshake_and_links_to_caller_test() -> Nil {
  let started = process.new_subject()
  let replied = process.new_subject()
  let caller =
    process.spawn_unlinked(fn() {
      let assert Ok(#(pid, inbox)) =
        albedo_process.start_linked_worker(process.spawn, 1000, fn(inbox) {
          let assert Ok(message) = process.receive(inbox, 5000)
          process.send(replied, message)
          process.sleep_forever()
        })
      process.send(started, #(pid, inbox))
      process.sleep_forever()
    })
  let assert Ok(#(worker_pid, inbox)) = process.receive(started, 2000)
  let worker_down = process.monitor(worker_pid)
  process.send(inbox, "hello")
  assert process.receive(replied, 2000) == Ok("hello")
  // Linked to caller: killing the caller ends the worker too.
  process.kill(caller)
  let assert Ok(process.ProcessDown(_, down_pid, _)) =
    process.new_selector()
    |> process.select_specific_monitor(worker_down, fn(down) { down })
    |> process.selector_receive(2000)
  assert down_pid == worker_pid
}

pub fn start_linked_worker_timeout_kills_slow_worker_and_keeps_caller_alive_test() -> Nil {
  let spawned = process.new_subject()
  let outcome = process.new_subject()
  let caller =
    process.spawn_unlinked(fn() {
      let release = process.new_subject()
      let spawn = fn(_run: fn() -> Nil) {
        process.spawn(fn() {
          process.send(spawned, process.self())
          process.sleep_forever()
        })
      }
      let result =
        albedo_process.start_linked_worker(spawn, 50, fn(_subject) { Nil })
      process.send(outcome, #(result, release))
      let _ = process.receive(release, 5000)
      Nil
    })
  let caller_down = process.monitor(caller)
  let assert Ok(slow_pid) = process.receive(spawned, 2000)
  let slow_down = process.monitor(slow_pid)

  let assert Ok(#(Error(Nil), release)) = process.receive(outcome, 2000)
  let assert Ok(process.ProcessDown(_, down_pid, process.Killed)) =
    process.new_selector()
    |> process.select_specific_monitor(slow_down, fn(down) { down })
    |> process.selector_receive(2000)
  assert down_pid == slow_pid

  assert process.is_alive(caller)
  assert process.new_selector()
    |> process.select_specific_monitor(caller_down, fn(_) { True })
    |> process.selector_receive(100)
    == Error(Nil)

  process.send(release, Nil)
  let assert Ok(process.ProcessDown(_, _, process.Normal)) =
    process.new_selector()
    |> process.select_specific_monitor(caller_down, fn(down) { down })
    |> process.selector_receive(2000)
  Nil
}

/// Wait for the monitor before allocating under the 8 MiB limit.
fn limited(work: fn() -> Int) -> process.ExitReason {
  let ready = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      albedo_process.limit_memory(1_048_576)
      let begin = process.new_subject()
      process.send(ready, begin)
      let assert Ok(Nil) = process.receive(begin, 5000)
      work()
    })
  let assert Ok(begin) = process.receive(ready, 5000)
  let down = process.monitor(pid)
  process.send(begin, Nil)
  let assert Ok(process.ProcessDown(_, _, reason)) =
    process.new_selector()
    |> process.select_specific_monitor(down, fn(down) { down })
    |> process.selector_receive(20_000)
  reason
}

/// Holds `count` separate binaries of 1 MiB through a collection.
fn hold_binaries(count: Int) -> Int {
  let held =
    list.repeat(Nil, count) |> list.map(fn(_) { copy(<<0>>, 1_048_576) })
  let _ = garbage_collect()
  list.length(held)
}

pub fn a_memory_limit_counts_the_binaries_a_process_holds_test() -> Nil {
  assert limited(fn() { hold_binaries(16) }) == process.Killed
  assert limited(fn() { hold_binaries(4) }) == process.Normal
}

pub fn a_memory_limit_counts_the_heap_test() -> Nil {
  let hold = fn(words) { list.length(list.repeat(0, words / 2)) }
  assert limited(fn() { hold(2_097_152) }) == process.Killed
  assert limited(fn() { hold(65_536) }) == process.Normal
}

@external(erlang, "binary", "copy")
fn copy(bytes: BitArray, times: Int) -> BitArray

@external(erlang, "erlang", "garbage_collect")
fn garbage_collect() -> Bool

pub fn unlink_and_kill_ends_linked_child_without_killing_caller_test() -> Nil {
  let ready = process.new_subject()
  let survived = process.new_subject()
  let caller =
    process.spawn_unlinked(fn() {
      let go = process.new_subject()
      let release = process.new_subject()
      let child = process.spawn(fn() { process.sleep_forever() })
      process.send(ready, #(child, go))
      let assert Ok(Nil) = process.receive(go, 2000)
      albedo_process.unlink_and_kill(child)
      process.send(survived, release)
      let _ = process.receive(release, 5000)
      Nil
    })
  let caller_down = process.monitor(caller)
  let assert Ok(#(child, go)) = process.receive(ready, 2000)
  let child_down = process.monitor(child)
  process.send(go, Nil)

  let assert Ok(release) = process.receive(survived, 2000)
  let assert Ok(process.ProcessDown(_, down_pid, process.Killed)) =
    process.new_selector()
    |> process.select_specific_monitor(child_down, fn(down) { down })
    |> process.selector_receive(2000)
  assert down_pid == child

  assert process.is_alive(caller)
  assert process.new_selector()
    |> process.select_specific_monitor(caller_down, fn(_) { True })
    |> process.selector_receive(100)
    == Error(Nil)

  process.send(release, Nil)
  let assert Ok(process.ProcessDown(_, _, process.Normal)) =
    process.new_selector()
    |> process.select_specific_monitor(caller_down, fn(down) { down })
    |> process.selector_receive(2000)
  Nil
}
