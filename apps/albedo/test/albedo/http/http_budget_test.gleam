//// Response budgets (`http_api.bounded_items`, `bounded_catalog`): a page
//// keeps the longest prefix of items whose encoded sizes, plus their
//// per-item overhead, fit the budget, and stops encoding at the first item
//// that does not fit. A catalog item over 65 536 encoded bytes makes the
//// page unavailable rather than silently shorter.
////
//// The defects are an off-by-one at the budget, sizes measured in characters
//// instead of encoded bytes, a later small item kept after a skipped large
//// one, and items encoded past the first excluded one. End-to-end pages
//// cannot place an item on the boundary or count encoder calls.

import albedo/http/http_api as api
import albedo_property
import albedo_sdk/http_api as sdk_http_api
import gleam/dynamic.{type Dynamic}
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import qcheck.{type Generator}

fn items() -> Generator(List(String)) {
  qcheck.generic_list(
    qcheck.string_from(
      qcheck.from_generators(qcheck.codepoint_from_strings("a", []), [
        qcheck.codepoint_from_strings("é", ["\"", "𝄞", "\n"]),
      ]),
    ),
    qcheck.bounded_int(0, 8),
  )
}

fn size(item: String) -> Int {
  string.code_unit_size(json.to_string(json.string(item)))
}

/// The longest prefix that fits, by a linear scan over prefix sums.
fn fitting(items: List(String), budget: Int, overhead: Int) -> Int {
  let sums =
    list.scan(items, 0, fn(total, item) { total + size(item) + overhead })
  list.take_while(sums, fn(total) { total <= budget }) |> list.length
}

pub fn a_page_keeps_the_longest_prefix_that_fits_test() -> Nil {
  use #(items, budget, overhead) <- albedo_property.run(
    300,
    qcheck.tuple3(items(), qcheck.bounded_int(0, 60), qcheck.bounded_int(0, 2)),
  )
  put(0)
  let kept =
    sdk_http_api.bounded_items(items, budget, overhead, fn(item) {
      put(get() + 1)
      json.string(item)
    })
  let expected = fitting(items, budget, overhead)
  assert list.map(kept, fn(pair) { pair.0 }) == list.take(items, expected)
  // Encoding stops at the first excluded item.
  assert get() == int_min(expected + 1, list.length(items))
}

pub fn a_catalog_counts_separators_and_refuses_an_oversized_item_test() -> Nil {
  use #(items, budget, giant) <- albedo_property.run(
    200,
    qcheck.tuple3(
      items(),
      qcheck.bounded_int(0, 60),
      qcheck.option_from(qcheck.bounded_int(0, 8)),
    ),
  )
  // Optionally put an item of 65 535 characters (65 537 encoded bytes) in.
  let values = list.map(items, json.string)
  let #(values, sizes) = case giant {
    Some(at) -> {
      let #(front, back) = list.split(list.map(items, size), at)
      let #(vfront, vback) = list.split(values, at)
      #(
        list.flatten([vfront, [json.string(string.repeat("x", 65_535))], vback]),
        list.flatten([front, [65_537], back]),
      )
    }
    None -> #(values, list.map(items, size))
  }
  let outcome = api.bounded_catalog(values, budget, fn(value) { value })
  // Walk as the contract reads: an oversized item reached fails the page.
  let expected =
    list.try_fold(sizes, #(0, budget, False), fn(state, size) {
      let #(kept, left, stopped) = state
      case stopped, size > 65_536, size + 1 > left {
        True, _, _ -> Ok(state)
        False, True, _ -> Error(Nil)
        False, False, True -> Ok(#(kept, left, True))
        False, False, False -> Ok(#(kept + 1, left - size - 1, False))
      }
    })
  case expected {
    Error(Nil) -> {
      let assert Error(sdk_http_api.Failure(503, "catalog_item_unavailable", _)) =
        outcome
      Nil
    }
    Ok(#(kept, _, _)) -> {
      assert result.map(outcome, list.length) == Ok(kept)
    }
  }
}

fn int_min(a: Int, b: Int) -> Int {
  case a < b {
    True -> a
    False -> b
  }
}

@external(erlang, "erlang", "put")
fn erlang_put(key: String, value: Int) -> Dynamic

fn put(value: Int) -> Nil {
  let _ = erlang_put("http_budget_test", value)
  Nil
}

@external(erlang, "erlang", "get")
fn erlang_get(key: String) -> Int

fn get() -> Int {
  erlang_get("http_budget_test")
}
