//// Summarizer chunks must preserve row order and keep a unit together,
//// even if it exceeds the budget by itself.

import albedo_property
import albedo_sdk/compaction
import gleam/list
import qcheck

pub fn chunks_fill_the_budget_without_splitting_units_test() -> Nil {
  use #(costs, budget) <- albedo_property.run(
    100,
    qcheck.tuple2(
      qcheck.generic_list(qcheck.bounded_int(0, 8), qcheck.bounded_int(0, 20)),
      qcheck.bounded_int(0, 12),
    ),
  )
  // Charge each pair's cost to its first row.
  let units =
    list.index_map(costs, fn(cost, index) {
      #([#(2 * index, cost), #(2 * index + 1, 0)], cost)
    })
  let chunks = compaction.chunk_units(units, budget)
  assert list.flatten(chunks) == list.flat_map(units, fn(unit) { unit.0 })
  let total = fn(rows: List(#(Int, Int))) {
    list.fold(rows, 0, fn(sum, row) { sum + row.1 })
  }
  list.each(chunks, fn(chunk) {
    assert chunk != []
    assert list.length(chunk) % 2 == 0
    assert list.length(chunk) == 2 || total(chunk) <= budget
  })
  list.each(list.window_by_2(chunks), fn(pair) {
    let assert [#(_, next), ..] = pair.1
    assert total(pair.0) + next > budget
  })
}
