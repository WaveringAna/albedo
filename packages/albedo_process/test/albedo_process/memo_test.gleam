//// Expiry and namespace type mismatches require direct clock and cache access.
//// Provider scenarios cannot observe reclamation of keys never read again.

import albedo_clock
import albedo_process/memo
import albedo_property/poll
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/list

pub fn put_until_expires_at_the_system_time_test() -> Nil {
  let values = memo.new("memo_test/system", decode.int)
  memo.put_until(values, "live", 1, until: albedo_clock.system_ms() + 60_000)
  memo.put_until(values, "past", 2, until: albedo_clock.system_ms() - 1)
  assert memo.get(values, "live") == Ok(1)
  assert memo.get(values, "past") == Error(Nil)
}

pub fn put_for_expires_after_monotonic_time_test() -> Nil {
  let values = memo.new("memo_test/monotonic", decode.string)
  memo.put_for(values, "live", "kept", for: 60_000)
  memo.put_for(values, "spent", "gone", for: 0)
  assert memo.get(values, "spent") == Error(Nil)
  assert memo.get(values, "live") == Ok("kept")
}

pub fn handles_with_the_same_key_do_not_collide_test() -> Nil {
  let numbers: memo.Memo(Int) = memo.new("memo_test/numbers", decode.int)
  let names: memo.Memo(String) = memo.new("memo_test/names", decode.string)
  memo.put_for(numbers, "shared", 7, for: 60_000)
  assert memo.get(names, "shared") == Error(Nil)
  memo.put_for(names, "shared", "seven", for: 60_000)
  assert memo.get(numbers, "shared") == Ok(7)
  assert memo.get(names, "shared") == Ok("seven")
}

pub fn values_outlive_the_process_that_stored_them_test() -> Nil {
  let values = memo.new("memo_test/outlive", decode.string)
  let pid =
    process.spawn_unlinked(fn() {
      memo.put_for(values, "key", "stored", for: 60_000)
    })
  let monitor = process.monitor(pid)
  let assert Ok(Nil) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(5000)
  assert memo.get(values, "key") == Ok("stored")
}

pub fn remove_drops_the_entry_test() -> Nil {
  let values = memo.new("memo_test/remove", decode.int)
  memo.put_for(values, "key", 1, for: 60_000)
  memo.remove(values, "key")
  assert memo.get(values, "key") == Error(Nil)
}

pub fn same_namespace_with_another_type_returns_a_miss_test() -> Nil {
  let integers = memo.new("memo_test/type", decode.int)
  let strings = memo.new("memo_test/type", decode.string)
  memo.put_for(integers, "key", 1, for: 60_000)
  assert memo.get(strings, "key") == Error(Nil)
}

pub fn sweep_reclaims_keys_never_read_test() -> Nil {
  let values = memo.new("memo_test/sweep", decode.int)
  memo.put_for(values, "unused", 1, for: 0)
  assert poll.eventually(10_000, 10, fn() { !memo.holds("memo_test/sweep") })
  memo.put_for(values, "replaced", 1, for: 0)
  memo.put_for(values, "replaced", 2, for: 60_000)
  assert !swept("memo_test/sweep")
  assert memo.get(values, "replaced") == Ok(2)
}

/// Whether a sweep now drops every entry of `namespace`.
fn swept(namespace: String) -> Bool {
  memo.sweep_now()
  !memo.holds(namespace)
}

pub fn capacity_evicts_the_oldest_write_test() -> Nil {
  let values = memo.new("memo_test/capacity", decode.int)
  list.repeat(Nil, 1025)
  |> list.index_map(fn(_, index) { index })
  |> list.each(fn(key) {
    memo.put_for(values, int.to_string(key), key, for: 60_000)
  })
  assert memo.get(values, "0") == Error(Nil)
  assert memo.get(values, "1") == Ok(1)
  assert memo.get(values, "1024") == Ok(1024)
}
