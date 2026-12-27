//// Which saves let an automatic release stop the kernel. Most checkpoints skip
//// a name or two that cannot be pickled, so a resting kernel that kept them
//// would almost never go; lost retained output and failed saves still keep it.

import albedo/kernel as python
import albedo/session/history/session_namespace
import gleam/option.{None, Some}

fn saved(
  missed: List(#(String, String)),
  output_lost: option.Option(List(String)),
) -> Result(python.Saved, String) {
  Ok(python.Saved(["kept"], missed, "pickle", [], [], output_lost, None))
}

const skipped = [#("match", "cannot pickle 're.Match' object")]

pub fn a_resting_kernel_goes_even_when_its_save_skipped_names_test() -> Nil {
  assert session_namespace.may_release(
    saved(skipped, Some([])),
    automatic: True,
    resting: True,
  )
  assert session_namespace.may_release(
    saved([], Some([])),
    automatic: True,
    resting: True,
  )
}

pub fn a_turn_waiting_on_its_model_keeps_a_kernel_with_skipped_names_test() -> Nil {
  assert !session_namespace.may_release(
    saved(skipped, None),
    automatic: True,
    resting: False,
  )
  assert session_namespace.may_release(
    saved([], None),
    automatic: True,
    resting: False,
  )
}

pub fn lost_output_and_failed_saves_still_keep_the_kernel_test() -> Nil {
  assert !session_namespace.may_release(
    saved([], Some(["output"])),
    automatic: True,
    resting: True,
  )
  assert !session_namespace.may_release(
    Error("the kernel could not write its variables"),
    automatic: True,
    resting: True,
  )
  // A person asking for the release still gets it, except for a failed save.
  assert session_namespace.may_release(
    saved(skipped, Some(["output"])),
    automatic: False,
    resting: False,
  )
  assert !session_namespace.may_release(
    Error("timeout"),
    automatic: False,
    resting: True,
  )
}
