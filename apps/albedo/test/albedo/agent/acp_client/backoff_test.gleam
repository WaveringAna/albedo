//// When a failed fold of an agent session's history is tried again. A rule
//// that tried again with nothing changed would spend the agent's summary
//// prompts at every turn, and one that never tried again would leave the
//// history unfolded for good.

import albedo/agent/acp_client/backoff.{Failed}
import albedo_property
import gleam/list
import gleam/option.{None, Some}
import qcheck

pub fn a_fold_that_never_failed_is_due_test() -> Nil {
  assert backoff.due(None, 0)
  assert backoff.failed(None, 13_500) == Failed(13_500, 1)
  assert backoff.failed(Some(Failed(13_500, 1)), 16_000) == Failed(16_000, 2)
}

pub fn a_failed_fold_waits_for_an_eighth_more_test() -> Nil {
  let once = Some(Failed(80_000, 1))
  assert !backoff.due(once, 80_000)
  assert !backoff.due(once, 89_999)
  assert backoff.due(once, 90_000)
  // A small conversation still waits for a thousand tokens or so.
  assert !backoff.due(Some(Failed(800, 1)), 1823)
  assert backoff.due(Some(Failed(800, 1)), 1824)
}

pub fn each_further_failure_waits_longer_and_none_waits_for_ever_test() -> Nil {
  use #(held, grown) <- albedo_property.run(
    200,
    qcheck.tuple2(
      qcheck.bounded_int(0, 2_000_000),
      qcheck.bounded_int(0, 2_000_000),
    ),
  )
  let due = fn(times) { backoff.due(Some(Failed(held, times)), held + grown) }
  // Nothing is tried again where it failed, or sooner after more failures.
  assert !backoff.due(Some(Failed(held, 1)), held)
  assert list.all([1, 2, 3, 4, 8], fn(times) { due(times) || !due(times + 1) })
  // A conversation that doubled, and grew by a few thousand tokens, is
  // always tried.
  assert grown < held + 8192 || list.all([1, 2, 3, 4, 9], due)
}
