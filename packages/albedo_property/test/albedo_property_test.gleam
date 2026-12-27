//// A wrong mapping would make the gate random, ignore a reproduction seed, or
//// hide which seed failed.

import albedo_property.{Budget}
import albedo_property/poll
import albedo_protect
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit
import qcheck
import qcheck/random
import qcheck/shrink
import qcheck/tree

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn the_variables_choose_the_seed_and_budget_test() -> Nil {
  assert albedo_property.budget(None, None, 50)
    == Ok(Budget(seed: albedo_property.gate_seed, cases: 50))
  assert albedo_property.budget(Some("42"), Some("9000"), 50)
    == Ok(Budget(seed: 42, cases: 9000))
  let assert Ok(Budget(cases: 50, ..)) =
    albedo_property.budget(Some("random"), None, 50)
  assert albedo_property.budget(Some("seed"), None, 50) == Error(Nil)
  assert albedo_property.budget(None, Some("0"), 50) == Error(Nil)
}

pub fn a_failure_still_fails_with_the_seed_and_shrunk_value_test() -> Nil {
  let assert Error(crash) =
    albedo_protect.rescue(fn() {
      albedo_property.run(100, qcheck.bounded_int(0, 1000), fn(n) {
        assert n < 10
      })
    })
  let assert Ok(report) =
    decode.run(crash.reason, decode.at([atom.create("message")], decode.string))
  assert string.starts_with(
    report,
    "property failed with ALBEDO_PROPERTY_SEED=1 ALBEDO_PROPERTY_CASES=100\n",
  )
  // qcheck shrinks the counterexample to the boundary.
  assert string.contains(report, "10")
}

type Op {
  Op(Int)
}

/// Histories follow the weights, and within a gate-sized budget every
/// choice draws every value its own generator offers. qcheck's
/// `generic_list` over `from_weighted_generators` chains each case's seed
/// into the next, so 60 cases of this shape reached 25 of the 32 values.
pub fn sequences_follow_the_weights_and_vary_test() -> Nil {
  let weights = [2, 3, 1, 2, 3, 1, 2, 3]
  let generator =
    albedo_property.sequence(
      list.index_map(weights, fn(weight, k) {
        #(
          weight,
          qcheck.map(qcheck.bounded_int(0, 3), fn(n) { Op(k * 10 + n) }),
        )
      }),
      3,
      14,
    )
  let me = process.new_subject()
  albedo_property.run(60, generator, fn(history) { process.send(me, history) })
  let histories = drain(me, [])
  let ops = list.flatten(histories)
  assert list.length(list.unique(ops)) == 32
  assert list.all(histories, fn(h) {
    list.length(h) >= 3 && list.length(h) <= 14
  })
  let total = list.length(ops)
  list.index_map(weights, fn(weight, k) {
    let drawn = list.count(ops, fn(op) { op_kind(op) == k })
    let expected = total * weight / 17
    assert drawn * 100 >= expected * 60 && drawn * 100 <= expected * 140
  })
  Nil
}

fn op_kind(op: Op) -> Int {
  let Op(n) = op
  n / 10
}

fn drain(
  inbox: process.Subject(List(Op)),
  drawn: List(List(Op)),
) -> List(List(Op)) {
  case process.receive(inbox, 0) {
    Ok(history) -> drain(inbox, [history, ..drawn])
    Error(Nil) -> list.reverse(drawn)
  }
}

/// A failing history shrinks to a short one that still fails.
pub fn sequences_shrink_by_length_test() -> Nil {
  let generator =
    albedo_property.sequence(
      [#(1, qcheck.return(Op(0))), #(1, qcheck.return(Op(1)))],
      0,
      30,
    )
  let assert Error(crash) =
    albedo_protect.rescue(fn() {
      albedo_property.run(200, generator, fn(ops) {
        assert list.count(ops, fn(op) { op == Op(1) }) < 3
      })
    })
  let assert Ok(report) =
    decode.run(crash.reason, decode.at([atom.create("message")], decode.string))
  assert string.contains(report, "Op(1), Op(1)")
}

/// A failure whose cases are slow still fails promptly: shrinking stops
/// once its budget is spent, at a value that failed.
pub fn a_slow_failure_stops_shrinking_at_its_budget_test() -> Nil {
  use clock <- poll.with_manual_clock(0)
  // Every seed starts far enough above the failure threshold to keep
  // shrinking after the budget runs out.
  let large =
    qcheck.generator(random.int(1000, 1_000_000), fn(n) {
      tree.new(n, shrink.int_towards(0))
    })
  let assert Error(crash) =
    albedo_protect.rescue(fn() {
      use n <- albedo_property.run_shrinking_with_clock(
        50,
        200,
        clock.now_ms,
        large,
      )
      clock.advance_ms(50)
      assert n < 10
    })
  // The first failure starts the budget. Five candidates start at offsets
  // 0, 50, 100, 150 and 200. The one at 250 must not run.
  assert clock.now_ms() == 300
  let assert Ok(report) =
    decode.run(crash.reason, decode.at([atom.create("message")], decode.string))
  assert string.starts_with(
    report,
    "property failed with ALBEDO_PROPERTY_SEED=",
  )
}
