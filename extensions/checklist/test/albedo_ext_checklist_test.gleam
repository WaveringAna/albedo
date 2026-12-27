//// The checklist's ledger and stop hook are checked against a model in
//// apps/albedo/test/albedo/assembly/composition/tools/checklist_ledger_test.gleam, which
//// needs core's store; e2e/scenarios/storage/checklist_test.py moves its rows between daemons.

import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}
