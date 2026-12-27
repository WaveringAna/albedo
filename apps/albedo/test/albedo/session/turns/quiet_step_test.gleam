//// What the other cells of a step do to `end_turn()` and to a blocking `ask()`,
//// and what a late `end_turn()` does to a turn that did not run its cell.

import albedo/support/turn_harness as h
import albedo_ext_questions/extension as questions_extension
import albedo_ext_run/extension as run_extension
import gleam/list
import gleam/string

fn requests_after(cells: List(String)) -> Int {
  let cells =
    list.index_map(cells, fn(code, index) {
      case index {
        0 -> #("c1", code)
        _ -> #("c2", code)
      }
    })
  let harness =
    h.start([h.pythons(cells), h.text("read it")], [
      run_extension.extension(),
      questions_extension.extension(),
    ])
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

pub fn a_blocking_question_ends_the_turn_whatever_its_step_printed_test() -> Nil {
  let ask = "await ask([{'question': 'Which one?'}])"
  assert requests_after(["print('0 failed')", ask]) == 1
  assert requests_after([ask, "print('0 failed')"]) == 1
}

pub fn waiting_on_an_open_question_ends_the_turn_too_test() -> Nil {
  let wait =
    "asked = await ask([{'question': 'Which one?'}], blocking=False)\nawait questions.wait(asked.id)"
  assert requests_after(["print('0 failed')", wait]) == 1
}

/// The second cell goes to the background and outlives its turn. Its own timer
/// is set before its code runs, so the threshold it restores is for later
/// cells. The next turn's cell lets it call `end_turn()` and waits for the
/// answer, so the call lands while that turn's step runs. The late cell then
/// stays running, because its completion notice would steer the turn on.
pub fn a_late_end_turn_leaves_the_next_turn_running_test() -> Nil {
  let harness =
    h.start(
      [
        h.python(
          "c1",
          "import albedo_cells\nalbedo_cells.BACKGROUND_SECONDS = 0.05\ngo, late = asyncio.Event(), asyncio.Future()",
        ),
        h.python(
          "c2",
          "albedo_cells.BACKGROUND_SECONDS = 60\nawait go.wait()\ntry:\n    await end_turn()\n    late.set_result('quieted')\nexcept Exception as error:\n    late.set_result(str(error))\nawait asyncio.sleep(60)",
        ),
        h.text("it runs in the background"),
        h.python("c3", "go.set()\nawait late"),
        h.text("read the late answer"),
      ],
      [run_extension.extension()],
    )
  let _ = h.say(harness, "start")
  h.idle(harness, 20_000)
  assert list.length(h.requests(harness)) == 3
  let _ = h.say(harness, "next")
  h.idle(harness, 20_000)
  let count = list.length(h.requests(harness))
  let seen = list.map(h.transcript(harness), h.describe) |> string.join("\n")
  h.stop(harness)
  assert count == 5
  assert string.contains(seen, "the turn that ran this cell has ended")
}
