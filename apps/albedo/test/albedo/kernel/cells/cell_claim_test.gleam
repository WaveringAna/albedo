//// What becomes of a cell claim answered after its turn stopped waiting.
//// E2E reaches only a kernel that answers in time or one never asked: a
//// linked kernel slower than the claim window cannot be staged without a
//// product switch. The window itself is a property in kernel_policy_test.

import albedo/kernel/process/recovery
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None, Some}
import gleeunit/should

fn frame(text: String) -> Dynamic {
  let assert Ok(value) = json.parse(text, decode.dynamic)
  value
}

pub fn a_result_answered_too_late_is_journaled_test() -> Nil {
  let assert Some(#(id, done)) =
    recovery.late_claim(frame(
      "{\"type\":\"cell_claim\",\"id\":\"ask-1\",\"ok\":true,\"done\":{\"type\":\"done\",\"id\":\"s/c\",\"status\":\"ok\",\"output\":\"x\"}}",
    ))
  id |> should.equal("s/c")
  decode.run(done, decode.at(["output"], decode.string))
  |> should.equal(Ok("x"))
}

pub fn a_late_claim_without_an_ended_cell_journals_nothing_test() -> Nil {
  // A backgrounded cell journals its own end; an unknown one has nothing.
  recovery.late_claim(frame(
    "{\"type\":\"cell_claim\",\"id\":\"ask-1\",\"ok\":true,\"done\":{\"type\":\"done\",\"id\":\"s/c\",\"status\":\"backgrounded\"}}",
  ))
  |> should.equal(None)
  recovery.late_claim(frame(
    "{\"type\":\"cell_claim\",\"id\":\"ask-1\",\"ok\":true}",
  ))
  |> should.equal(None)
  recovery.late_claim(frame(
    "{\"type\":\"job_list\",\"id\":\"ask-1\",\"ok\":true}",
  ))
  |> should.equal(None)
}
