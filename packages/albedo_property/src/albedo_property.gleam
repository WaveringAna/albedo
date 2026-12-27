//// qcheck properties under the repository's seed and budget convention
//// (robot-docs/testing.md#seeds-and-budgets).
////
//// `ALBEDO_PROPERTY_SEED` unset runs the gate's fixed seed, `random` a fresh
//// one, and an integer that seed. `ALBEDO_PROPERTY_CASES` replaces each
//// property's gate budget. A failure prints the seed and budget before
//// qcheck's report of the original and shrunk values, so the log alone
//// reproduces it.
////
//// Use it from tests only: add it under `[dev_dependencies]`.

import albedo_clock
import albedo_env
import albedo_protect
import gleam/bool
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import qcheck

/// The seed every property runs with when `ALBEDO_PROPERTY_SEED` is unset.
pub const gate_seed = 1

/// The seed and case count one property runs with.
pub type Budget {
  Budget(seed: Int, cases: Int)
}

/// Check `property` against `gate_cases` generated values in the gate, or as
/// many as `ALBEDO_PROPERTY_CASES` asks for. It panics with the seed and
/// the shrunk value when a value fails.
pub fn run(
  gate_cases: Int,
  generator: qcheck.Generator(a),
  property: fn(a) -> Nil,
) -> Nil {
  let Budget(seed:, cases:) = case
    budget(
      albedo_env.lookup("ALBEDO_PROPERTY_SEED"),
      albedo_env.lookup("ALBEDO_PROPERTY_CASES"),
      gate_cases,
    )
  {
    Ok(parsed) -> parsed
    Error(Nil) -> {
      // nolint: avoid_panic -- Test runner fails EUnit when ALBEDO_PROPERTY_* env vars are invalid.
      panic as "ALBEDO_PROPERTY_SEED must be unset, \"random\", or an integer, and ALBEDO_PROPERTY_CASES a positive integer"
    }
  }
  let config =
    qcheck.default_config()
    |> qcheck.with_seed(qcheck.seed(seed))
    |> qcheck.with_test_count(cases)
  case albedo_protect.rescue(fn() { qcheck.run(config, generator, property) }) {
    Ok(Nil) -> Nil
    Error(crash) -> {
      // qcheck's report, with the original and shrunk values, is the panic
      // message. Keep it and name the seed in front of it.
      let report =
        decode.run(
          crash.reason,
          decode.at([atom.create("message")], decode.string),
        )
        |> result.lazy_unwrap(fn() { albedo_protect.describe(crash.reason) })
      // nolint: avoid_panic -- Test runner fails the EUnit test with the seed and shrunk report.
      panic as {
        "property failed with ALBEDO_PROPERTY_SEED="
        <> int.to_string(seed)
        <> " ALBEDO_PROPERTY_CASES="
        <> int.to_string(cases)
        <> "\n"
        <> report
      }
    }
  }
}

/// The budget the two variables ask for. A random seed is drawn here, so the
/// failure report can name it.
pub fn budget(
  seed: Option(String),
  cases: Option(String),
  gate_cases: Int,
) -> Result(Budget, Nil) {
  let seed = case seed {
    None | Some("") -> Ok(gate_seed)
    Some("random") -> Ok(int.random(1_000_000_000))
    Some(text) -> int.parse(text)
  }
  let cases = case cases {
    None | Some("") -> Ok(gate_cases)
    Some(text) -> int.parse(text)
  }
  case seed, cases {
    Ok(seed), Ok(cases) if cases > 0 -> Ok(Budget(seed:, cases:))
    _, _ -> Error(Nil)
  }
}

/// An eunit test with its own time limit, as `within` returns it.
pub type Timed =
  #(atom.Atom, Int, fn() -> Nil)

/// An eunit test with its own time limit, for a test that runs longer than
/// eunit's default. Return it from a function whose name ends in `_test_`:
///
/// ```gleam
/// pub fn a_long_model_test_() -> albedo_property.Timed {
///   albedo_property.within(120, fn() { ... })
/// }
/// ```
pub fn within(seconds: Int, body: fn() -> Nil) -> Timed {
  #(atom.create("timeout"), seconds, body)
}

/// Operation histories of `min` to `max` operations, each drawn from
/// `choices` in proportion to its weight, for model-based properties.
///
/// `qcheck.generic_list` over `qcheck.from_weighted_generators` builds each
/// case from the seed the previous one left, so consecutive cases repeat
/// one history with an operation added, and the drawn mix drifts from the
/// weights: a gate budget of a few dozen cases then sees a few histories.
/// Here qcheck draws only a length and a seed; the operations are expanded
/// from the seed with a generator of their own, each from its choice's
/// generator. Shrinking shortens the history and keeps its prefix; the
/// operations themselves do not shrink.
pub fn sequence(
  choices: List(#(Int, qcheck.Generator(a))),
  min: Int,
  max: Int,
) -> qcheck.Generator(List(a)) {
  case choices {
    [] -> {
      // nolint: avoid_panic -- Caller contract violation: sequence requires at least one choice.
      panic as "sequence needs at least one choice"
    }
    [first, ..rest] -> {
      let total = list.fold(choices, 0, fn(sum, choice) { sum + choice.0 })
      use <- bool.lazy_guard(
        when: total <= 0 || min < 0 || max < min,
        return: fn() {
          // nolint: avoid_panic -- Caller contract violation: sequence requires positive weight and 0 <= min <= max.
          panic as "sequence needs a positive total weight and 0 <= min <= max"
        },
      )
      use #(length, seed) <- qcheck.map(qcheck.tuple2(
        qcheck.bounded_int(min, max),
        qcheck.bounded_int(0, 2_147_483_646),
      ))
      expand(first, rest, total, length, mix(seed), [])
    }
  }
}

fn expand(
  first: #(Int, qcheck.Generator(a)),
  rest: List(#(Int, qcheck.Generator(a))),
  total: Int,
  left: Int,
  state: Int,
  drawn: List(a),
) -> List(a) {
  case left {
    0 -> list.reverse(drawn)
    _ -> {
      let state = step(state)
      let pick = { state / 65_536 } % total
      let state = step(state)
      case
        qcheck.generate(
          chosen(first, rest, pick),
          1,
          qcheck.seed(state / 65_536),
        )
      {
        #([value, ..], _) ->
          expand(first, rest, total, left - 1, state, [value, ..drawn])
        #([], _) -> {
          // nolint: avoid_panic -- qcheck.generate with constant count 1 always returns a non-empty list.
          panic as "qcheck.generate(1) returned an empty list"
        }
      }
    }
  }
}

fn chosen(
  first: #(Int, qcheck.Generator(a)),
  rest: List(#(Int, qcheck.Generator(a))),
  pick: Int,
) -> qcheck.Generator(a) {
  let #(weight, generator) = first
  case rest {
    [] -> generator
    [next, ..more] ->
      case pick < weight {
        True -> generator
        False -> chosen(next, more, pick - weight)
      }
  }
}

/// A 64-bit linear congruential step (Knuth's MMIX constants).
fn step(state: Int) -> Int {
  { state * 6_364_136_223_846_793_005 + 1_442_695_040_888_963_407 }
  % 18_446_744_073_709_551_616
}

/// Spread a small seed over the state so nearby seeds diverge at once.
fn mix(seed: Int) -> Int {
  step(step(seed + 0x9E37_79B9))
}

/// `run` for a property whose failing cases are slow, such as a model that
/// waits out a deadline before it can report a mismatch. qcheck shrinks a
/// failure without limit, so such a property can outlast its eunit bound
/// and time out instead of failing. Once a case has failed and `shrink_ms`
/// have passed since, the remaining shrink candidates are skipped (counted
/// as passing), so the report names the smallest failing value found by
/// then, never one that did not fail.
pub fn run_shrinking_for(
  gate_cases: Int,
  shrink_ms: Int,
  generator: qcheck.Generator(a),
  property: fn(a) -> Nil,
) -> Nil {
  run_shrinking_with_clock(
    gate_cases,
    shrink_ms,
    albedo_clock.monotonic_ms,
    generator,
    property,
  )
}

@internal
pub fn run_shrinking_with_clock(
  gate_cases: Int,
  shrink_ms: Int,
  now_ms: fn() -> Int,
  generator: qcheck.Generator(a),
  property: fn(a) -> Nil,
) -> Nil {
  let failed_at = new_cell()
  run(gate_cases, generator, fn(value) {
    let spent = case read_cell(failed_at) {
      Some(at) -> now_ms() - at > shrink_ms
      None -> False
    }
    use <- bool.guard(when: spent, return: Nil)
    case albedo_protect.rescue(fn() { property(value) }) {
      Ok(Nil) -> Nil
      Error(crash) -> {
        record_first_failure(failed_at, now_ms)
        albedo_protect.raise(crash)
      }
    }
  })
}

fn record_first_failure(failed_at: Key, now_ms: fn() -> Int) -> Nil {
  case read_cell(failed_at) {
    None -> write_cell(failed_at, now_ms())
    Some(_) -> Nil
  }
}

/// The property runs in the calling process, so the time of its first
/// failure is kept in that process's dictionary under a fresh key.
type Key

fn new_cell() -> Key {
  make_ref()
}

fn read_cell(key: Key) -> Option(Int) {
  decode.run(get(key), decode.int) |> option.from_result
}

fn write_cell(key: Key, value: Int) -> Nil {
  let _previous = put(key, value)
  Nil
}

@external(erlang, "erlang", "make_ref")
fn make_ref() -> Key

@external(erlang, "erlang", "get")
fn get(key: Key) -> decode.Dynamic

@external(erlang, "erlang", "put")
fn put(key: Key, value: Int) -> decode.Dynamic
