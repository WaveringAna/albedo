//// Exhaustive small cases for where a pin move puts the pins: the arithmetic
//// has edge cases (no room, the front of the list, ties, legacy unnumbered
//// pins) that a handful of E2E moves through the daemon cannot all reach.

import albedo/records/storage/sessions/session_configuration
import gleam/int
import gleam/list
import gleam/order
import gleam/string

fn through(from: Int, to: Int) -> List(Int) {
  int.range(to, from - 1, [], list.prepend)
}

/// Every list of up to five pins numbered in order from -1 (unnumbered) to 6.
fn numberings(length: Int, from: Int) -> List(List(Int)) {
  case length {
    0 -> [[]]
    _ ->
      through(from, 6)
      |> list.flat_map(fn(first) {
        numberings(length - 1, first)
        |> list.map(fn(rest) { [first, ..rest] })
      })
  }
}

fn renumbered(
  pins: List(#(String, Int)),
  changed: List(#(String, Int)),
) -> List(#(String, Int)) {
  list.map(pins, fn(pin) {
    case list.key_find(changed, pin.0) {
      Ok(order) -> #(pin.0, order)
      Error(Nil) -> pin
    }
  })
}

fn sorted(pins: List(#(String, Int))) -> List(String) {
  pins
  |> list.sort(fn(a, b) {
    int.compare(a.1, b.1) |> order.break_tie(string.compare(a.0, b.0))
  })
  |> list.map(fn(pin) { pin.0 })
}

pub fn every_move_lands_where_asked_test() -> Nil {
  through(1, 5)
  |> list.flat_map(numberings(_, -1))
  |> list.each(fn(numbers) {
    let pins =
      list.index_map(numbers, fn(order, index) {
        #("p" <> int.to_string(index), order)
      })
    list.each(pins, fn(moved) {
      let others = list.filter(pins, fn(pin) { pin.0 != moved.0 })
      through(0, list.length(others))
      |> list.each(fn(at) {
        let #(earlier, later) = list.split(others, at)
        let changed =
          session_configuration.place(
            moved.0,
            moved.1,
            list.reverse(earlier),
            later,
          )
        let after = renumbered(pins, changed)
        let wanted =
          list.flatten([earlier, [moved], later]) |> list.map(fn(pin) { pin.0 })
        let assert True = sorted(after) == wanted
        let assert True = list.all(changed, fn(pin) { pin.1 >= 0 })
        // Distinct numbers only change inside the stretch between the old and
        // the new place; an unnumbered legacy pin may push the ones after it.
        let assert Ok(from) =
          list.index_map(pins, fn(pin, index) { #(pin.0, index) })
          |> list.key_find(moved.0)
        let distinct =
          list.unique(numbers) == numbers && list.all(numbers, fn(n) { n >= 0 })
        let span = int.absolute_value(from - at) + 1
        let assert True = !distinct || list.length(changed) <= span
        Nil
      })
    })
  })
}
