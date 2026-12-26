//// What the other cells of a step do to `end_turn()`.

import albedo/support/turn_harness as h
import albedo_ext_run/extension as run_extension
import gleam/list

fn requests_after(cells: List(String)) -> Int {
  let cells =
    list.index_map(cells, fn(code, index) {
      case index {
        0 -> #("c1", code)
        _ -> #("c2", code)
      }
    })
  let harness =
    h.start([h.pythons(cells), h.text("read it")], [run_extension.extension()])
  let _ = h.say(harness, "start")
  h.idle(harness, 20_000)
  let count = list.length(h.requests(harness))
  h.stop(harness)
  count
}

pub fn a_printed_result_beside_end_turn_is_read_first_test() -> Nil {
  assert requests_after(["print('0 failed')", "await end_turn()"]) == 2
  assert requests_after(["await end_turn()", "print('0 failed')"]) == 2
}

pub fn a_failure_beside_end_turn_is_read_first_test() -> Nil {
  assert requests_after(["raise ValueError('no table')", "await end_turn()"])
    == 2
}

pub fn a_silent_cell_beside_end_turn_lets_the_turn_end_test() -> Nil {
  assert requests_after(["kept = 1", "await end_turn()"]) == 1
  assert requests_after(["'a receipt'", "await end_turn()"]) == 1
}

pub fn forced_end_turn_skips_its_own_output_test() -> Nil {
  assert requests_after(["kept = 1", "print('x')\nawait end_turn(force=True)"])
    == 1
}
