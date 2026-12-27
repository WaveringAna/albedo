//// Detect cross-session disclosure and false joins after slot reuse. The
//// table owner and clock exercise real ETS replacement, expiry and shutdown;
//// a codec test cannot observe these failures.

import albedo/runtime/ownership_support
import albedo/telemetry/delivery_receipts as receipts
import albedo_bytes/term
import albedo_json/fields
import albedo_model
import albedo_process/atomic
import albedo_property
import albedo_sdk/helper_trace.{Evicted, LateError, LateSuccess, Work}
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck

fn parsed(text: String) -> Dynamic {
  let assert Ok(value) = json.parse(text, decode.dynamic)
  value
}

fn unchanged(table: receipts.Table, session: String, trace: Dynamic) -> Nil {
  assert json.to_string(receipts.enrich(table, session, trace))
    == json.to_string(albedo_model.encode_value(trace))
}

fn timeout(serial: Int) -> Dynamic {
  parsed("{\"phase\":\"timeout\",\"serial\":" <> int.to_string(serial) <> "}")
}

fn trace(entries: List(Dynamic)) -> Dynamic {
  term.to_dynamic(dict.from_list([#("delivery", entries)]))
}

fn reported(id: String, body: String) -> Dynamic {
  term.to_dynamic(dict.from_list([#("id", id), #("delivery_json_v1", body)]))
}

pub fn only_exact_live_cell_gains_its_report_and_late_answer_test() -> Nil {
  let clock = atomic.new(1)
  let table = receipts.new_with_clock(fn() { atomic.get(clock, 1) })
  let base = parsed("{\"activities\":[],\"changes\":[],\"truncated\":false}")
  let read = fn(session, id) {
    receipts.read(table, session, id, base) |> json.to_string |> parsed
  }
  let body =
    "{\"delivery\":[{\"phase\":\"timeout\",\"serial\":1}],\"delivery_truncated\":true}"
  receipts.remember(table, "a", reported("one", body))
  receipts.put(table, "a", 1, LateSuccess, 12, None)
  assert read("a", "two") == base
  assert read("b", "one") == base
  let live = read("a", "one")
  assert fields.list(live, "activities") == Ok([])
  assert fields.list(live, "delivery") == Ok([timeout(1)])
  assert fields.bool_or(live, "delivery_truncated", False) == Ok(True)
  let assert Ok([late]) = fields.list(live, "delivery_late")
  assert fields.string(late, "outcome") == Ok("success")
  atomic.add(clock, 1, 600_000)
  assert read("a", "one") == base
  list.each(["{", "{}", body <> string.repeat(" ", 8192)], fn(bad) {
    receipts.remember(table, "a", reported("bad", bad))
    assert read("a", "bad") == base
  })
}

pub fn late_only_for_exact_live_session_and_serial_test() -> Nil {
  let clock = atomic.new(1)
  atomic.put(clock, 1, -660_000)
  let table = receipts.new_with_clock(fn() { atomic.get(clock, 1) })
  use serial <- albedo_property.run(32, qcheck.bounded_int(1, 65_536))
  // Expire the preceding case, keeping one table even on long runs.
  atomic.add(clock, 1, 600_000)
  let saved = trace([timeout(serial)])
  let other = serial + 256
  unchanged(table, "a", saved)
  receipts.put(table, "a", serial, LateError, 21, None)
  unchanged(table, "b", saved)
  unchanged(table, "a", trace([timeout(other)]))
  let prefix = string.repeat("x", 256)
  receipts.put(table, prefix <> "b", serial, Evicted, 24, None)
  unchanged(table, prefix, saved)
  atomic.add(clock, 1, 599_999)
  let live = receipts.enrich(table, "a", saved) |> json.to_string |> parsed
  let expected =
    dict.from_list([
      #("serial", dynamic.int(serial)),
      #("outcome", dynamic.string("error")),
      #("elapsed_us", dynamic.int(21)),
    ])
  assert fields.list(live, "delivery_late") == Ok([term.to_dynamic(expected)])
  atomic.add(clock, 1, 1)
  unchanged(table, "a", saved)
  receipts.put(table, "a", serial, LateError, 29, None)
  receipts.put(table, "a", other, Evicted, 30, None)
  unchanged(table, "a", saved)
}

pub fn only_bounded_timeout_rows_gain_the_numeric_helper_report_test() -> Nil {
  let table = receipts.new()
  let work = Work(17, 3, 1, 11)
  receipts.put(table, "secret", 1, LateSuccess, 25, Some(work))
  receipts.put(table, "secret", 2, Evicted, 26, None)
  let malformed = [
    dynamic.int(1),
    parsed("{\"phase\":\"timeout\",\"serial\":true}"),
    parsed("{\"phase\":\"timeout\",\"serial\":\"1\"}"),
    parsed("{\"phase\":\"answered\",\"serial\":1}"),
  ]
  let forged =
    parsed(
      "{\"delivery\":[{\"serial\":1,\"session\":\"secret\",\"phase\":\"timeout\"}]}",
    )
  unchanged(table, "other", forged)
  unchanged(table, "secret", trace(malformed))
  unchanged(table, "secret", parsed("{\"calls\":[\"other\"]}"))
  unchanged(table, "secret", parsed("{\"delivery\":false}"))
  let entries =
    list.append(malformed, list.repeat(dynamic.int(0), 10))
    |> list.append([timeout(1), timeout(2), timeout(1)])
  let saved =
    dict.from_list([
      #("delivery", dynamic.list(entries)),
      #("extra", dynamic.bool(True)),
    ])
  let expected =
    parsed(
      "[
    {\"serial\":1,\"outcome\":\"success\",\"elapsed_us\":25,
     \"work\":{\"elapsed_us\":17,\"requests\":3,\"rate_limits\":1,\"backoff_us\":11}},
    {\"serial\":2,\"outcome\":\"evicted\",\"elapsed_us\":26}
  ]",
    )
  let enriched = receipts.enrich(table, "secret", term.to_dynamic(saved))
  assert parsed(json.to_string(enriched))
    == term.to_dynamic(dict.insert(saved, "delivery_late", expected))
  let occupied = dict.insert(saved, "delivery_late", dynamic.int(1))
  unchanged(table, "secret", term.to_dynamic(occupied))
}

pub fn registry_shutdown_does_not_break_late_callbacks_or_trace_reads_test() -> Nil {
  let ready = process.new_subject()
  let pid = process.spawn_unlinked(fn() { process.send(ready, receipts.new()) })
  let assert Ok(table) = process.receive(ready, 10_000)
  ownership_support.await_down(pid)
  receipts.put(table, "a", 1, LateSuccess, 20, None)
  unchanged(table, "a", trace([timeout(1)]))
}
