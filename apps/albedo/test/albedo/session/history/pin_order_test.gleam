//// Where a moved pin lands (`session_configuration.place`).
////
//// Defects: a move that leaves the pin out of place, numbers that collide
//// or go negative, a renumbering that touches pins outside the move (whose
//// readers then hold a stale revision), and a no-op move that renumbers
//// anyway. The rule is the function's documentation: the pin goes after
//// `before` and ahead of `after`, and only the pins it renumbers come back.

import albedo/records/storage/sessions/session_configuration
import albedo_property
import gleam/dict
import gleam/int
import gleam/list
import qcheck.{type Generator}

/// Pins in order, numbered with small gaps (often none, sometimes from 0),
/// a pin among them to move, and where it goes.
fn case_() -> Generator(#(List(#(String, Int)), Int, Int)) {
  use #(start, gaps) <- qcheck.bind(qcheck.tuple2(
    qcheck.bounded_int(0, 3),
    qcheck.generic_list(qcheck.bounded_int(1, 3), qcheck.bounded_int(1, 8)),
  ))
  let pins =
    list.index_map(gaps, fn(_, index) { index })
    |> list.map_fold(start, fn(number, index) {
      let assert Ok(gap) = list.drop(gaps, index) |> list.first
      #(number + gap, #("p" <> int.to_string(index), number))
    })
  let pins = pins.1
  let count = list.length(pins)
  qcheck.map2(
    qcheck.bounded_int(0, count - 1),
    qcheck.bounded_int(0, count - 1),
    fn(moving, slot) { #(pins, moving, slot) },
  )
}

pub fn a_moved_pin_lands_in_place_and_others_keep_their_numbers_test() -> Nil {
  use #(pins, moving, slot) <- albedo_property.run(500, case_())
  let assert Ok(#(id, current)) = list.drop(pins, moving) |> list.first
  let others = list.filter(pins, fn(pin) { pin.0 != id })
  let before = list.take(others, slot)
  let after = list.drop(others, slot)
  let changes =
    session_configuration.place(id, current, list.reverse(before), after)
  let numbers = dict.merge(dict.from_list(pins), dict.from_list(changes))
  let wanted = list.flatten([before, [#(id, current)], after])
  let values =
    list.map(wanted, fn(pin) {
      let assert Ok(number) = dict.get(numbers, pin.0)
      number
    })
  // In the wanted order, strictly increasing, never negative.
  assert values == list.sort(values, int.compare)
  assert list.unique(values) == values
  assert list.all(values, fn(n) { n >= 0 })
  // Only renumbered pins come back.
  assert list.all(changes, fn(change) {
    let assert Ok(old) = dict.get(dict.from_list(pins), change.0)
    old != change.1
  })
  // Already in place: nothing changes.
  assert pins != wanted || changes == []
}
