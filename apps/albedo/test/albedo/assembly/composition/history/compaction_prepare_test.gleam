//// `compaction.prepare` against its documented contract, with a strategy and
//// notes layers that only record how they were called. Catches a request
//// that compacts twice, a projection that runs forced, a summary offered the
//// cached request when the cache has lapsed (or denied it while cached), a
//// forced compaction given up because the replay projection failed, a layer
//// that rewrites its notes when the strategy changed nothing, a cache
//// question asked when no compaction runs, hooks around a fold asked out of
//// order or for a fold that changed nothing, and hook context that misses a
//// summary, a merge or a notes rewrite, planned folds' included. Every real
//// strategy reaches these rules only through `prepare`, so a fake strategy
//// sees them all.

import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_model as types
import albedo_model/size
import albedo_property
import albedo_sdk/compaction.{type Context, type Prepared}
import albedo_sdk/compaction/row
import albedo_sdk/compaction_prompt
import albedo_sdk/extension
import albedo_sdk/store
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleeunit/should
import qcheck

/// What the fakes saw, in order.
type Call {
  Projected(force: Bool, current: Option(List(types.Input)))
  Compacted(force: Bool, current: Option(List(types.Input)))
  AskedCache
  Before(summarizes: Bool, shown: Bool)
  After(projected: Bool)
  Advanced
  /// What the strategy's summarizer was asked, and whether the hooks'
  /// context reached it.
  Summarized(purpose: compaction.SummaryPurpose, steered: Bool)
  LayerProjected(layer: Int)
  LayerCompacted(layer: Int, current: Option(List(types.Input)))
}

type Scenario {
  Scenario(
    force: Bool,
    replayable: Bool,
    due: Bool,
    /// Which projections fail, counting from 1.
    failing: List(Int),
    /// What the compaction answers: changed, unchanged, or an error.
    compacts: Result(Bool, Nil),
    layers: Int,
    policy: Option(compaction_prompt.Mode),
    /// A snapcompact-style fold, planned by the projection.
    planned: Bool,
    /// Whether the hooks before a fold give context.
    steer: Bool,
  )
}

fn scenario_generator() -> qcheck.Generator(Scenario) {
  use force <- qcheck.bind(qcheck.bool())
  use replayable <- qcheck.bind(qcheck.bool())
  use due <- qcheck.bind(qcheck.bool())
  use failing <- qcheck.bind(qcheck.generic_list(
    qcheck.bounded_int(1, 3),
    qcheck.bounded_int(0, 2),
  ))
  use compacts <- qcheck.bind(
    qcheck.from_generators(qcheck.return(Ok(True)), [
      qcheck.return(Ok(False)),
      qcheck.return(Error(Nil)),
    ]),
  )
  use layers <- qcheck.bind(qcheck.bounded_int(0, 2))
  use planned <- qcheck.bind(qcheck.bool())
  use steer <- qcheck.bind(qcheck.bool())
  use policy <- qcheck.map(
    qcheck.from_generators(qcheck.return(None), [
      qcheck.return(Some(compaction_prompt.Augment)),
      qcheck.return(Some(compaction_prompt.ReplaceSystem)),
    ]),
  )
  Scenario(
    force,
    replayable,
    due,
    failing,
    compacts,
    layers,
    policy,
    planned,
    steer,
  )
}

fn history() -> List(compaction.Row) {
  rows([types.User("old"), types.User("new")])
}

fn rows(inputs: List(types.Input)) -> List(compaction.Row) {
  list.map(inputs, row.wrote)
}

/// What the strategy's own fold asks its summarizer for; a notes layer asks
/// for its rewrite.
const purposes = [compaction.HistorySummary, compaction.SummaryMerge]

/// The strategy's own projection, and what each layer adds after it.
fn view_inputs() -> List(types.Input) {
  [types.User("view")]
}

fn layer_input(layer: Int) -> types.Input {
  types.User("layer " <> int.to_string(layer))
}

fn shown(layers: Int) -> List(types.Input) {
  list.append(view_inputs(), list.map(int_range(layers), layer_input))
}

fn int_range(count: Int) -> List(Int) {
  list.repeat(Nil, count) |> list.index_map(fn(_, index) { index })
}

fn run(
  scenario: Scenario,
  ledger: store.Store,
  retry: Option(compaction.Retry),
) -> #(Result(Prepared, String), List(Call)) {
  let log = process.new_subject()
  let projections = process.new_subject()
  process.send(projections, 0)
  let strategy =
    compaction.Strategy(
      name: "fake",
      project: fn(context: Context, _) {
        process.send(
          log,
          Projected(
            context.force,
            option.map(context.current, compaction.row_inputs),
          ),
        )
        let assert Ok(count) = process.receive(projections, 0)
        process.send(projections, count + 1)
        case list.contains(scenario.failing, count + 1), scenario.planned {
          True, _ -> Error("projection failed")
          False, False ->
            Ok(compaction.View(rows(view_inputs()), None, scenario.due, 0))
          False, True ->
            Ok(
              compaction.Planned(
                rows(view_inputs()),
                None,
                scenario.due,
                0,
                fn() {
                  process.send(log, Advanced)
                  case scenario.compacts {
                    Ok(_) ->
                      Ok(compaction.View(rows(view_inputs()), None, False, 0))
                    Error(Nil) -> Error("planned compaction failed")
                  }
                },
              ),
            )
        }
      },
      compact: fn(context: Context, _) {
        case scenario.policy {
          Some(compaction_prompt.ReplaceSystem) -> {
            assert context.replayable() == False
          }
          _ -> Nil
        }
        process.send(
          log,
          Compacted(
            context.force,
            option.map(context.current, compaction.row_inputs),
          ),
        )
        list.each(purposes, summarize(context, _))
        case scenario.compacts {
          Ok(changed) -> Ok(changed)
          Error(Nil) -> Error("compaction failed")
        }
      },
      notes: True,
      horizon: compaction.no_horizon,
    )
  let strategy =
    compaction.with_prompt_policy(
      strategy,
      option.map(scenario.policy, fn(mode) {
        compaction_prompt.Policy(mode, "custom")
      }),
    )
  let layers =
    list.map(int_range(scenario.layers), fn(layer) {
      compaction.Notes(
        name: "layer",
        read: fn(_, _) {
          Ok(fn(prepared) {
            process.send(log, LayerProjected(layer))
            add(prepared, layer)
          })
        },
        compact: fn(context, _, prepared) {
          process.send(
            log,
            LayerCompacted(
              layer,
              option.map(context.current, compaction.row_inputs),
            ),
          )
          summarize(context, compaction.NotesRewrite)
          Ok(add(prepared, layer))
        },
      )
    })
  let result =
    compaction.prepare_attempt(
      strategy,
      layers,
      context(scenario, ledger, log),
      history(),
      compaction.Lifecycle(
        before: fn(folding: compaction.Folding) {
          process.send(
            log,
            Before(folding.summarizes, option.is_some(folding.shown)),
          )
          case scenario.steer {
            True -> Some("STEER")
            False -> None
          }
        },
        after: fn(_, prepared) {
          process.send(log, After(option.is_some(prepared)))
        },
      ),
      retry,
    )
  #(result, drain(log, []))
}

fn summarize(context: Context, purpose: compaction.SummaryPurpose) -> Nil {
  let _ =
    context.summarize(compaction.SummaryRequest(
      "model",
      None,
      [],
      100,
      "summarize",
      None,
      purpose,
    ))
  Nil
}

fn add(prepared: Prepared, layer: Int) -> Prepared {
  compaction.Prepared(
    ..prepared,
    rows: list.append(prepared.rows, [row.wrote(layer_input(layer))]),
  )
}

fn drain(log: Subject(Call), calls: List(Call)) -> List(Call) {
  case process.receive(log, 0) {
    Ok(call) -> drain(log, [call, ..calls])
    Error(Nil) -> list.reverse(calls)
  }
}

fn context(
  scenario: Scenario,
  ledger: store.Store,
  log: Subject(Call),
) -> Context {
  compaction.Context(
    canonical_prefix: None,
    session: "prepare",
    model: "model",
    source: "model",
    capacity: None,
    session_window: Some(1000),
    force: scenario.force,
    summarize: fn(request: compaction.SummaryRequest) {
      process.send(
        log,
        Summarized(
          request.purpose,
          string.contains(request.instructions, "STEER"),
        ),
      )
      Ok(compaction.Summary("summary", False, None))
    },
    prior: compaction.no_prior,
    images: types.any_images,
    compacting: fn(_) { Nil },
    project: compaction.unprojected,
    replayable: fn() {
      process.send(log, AskedCache)
      scenario.replayable
    },
    current: None,
    storage: extension.unscoped(ledger),
    sizing: compaction.estimated_sizing(
      size.Route("", "prepare-test", size.by_bytes),
      "",
      [],
    ),
    prefix_revision: fn() { None },
  )
}

/// The calls the contract allows, worked out from the doc comments on
/// `prepare`, `Context.replayable`, `Context.current` and `Notes`.
fn expected(scenario: Scenario) -> #(Result(Prepared, Nil), List(Call)) {
  let Scenario(force:, replayable:, due:, failing:, layers:, planned:, ..) =
    scenario
  let fails = fn(n) { list.contains(failing, n) }
  let layer_projections = list.map(int_range(layers), LayerProjected)
  // A compaction, then the projection the provider has not seen, numbered
  // `n`: the layers rewrite their notes only when the state changed.
  let compact = fn(current, n, before) {
    expected_compaction(scenario, current, n, before)
  }
  case force, replayable {
    True, False -> compact(None, 1, [AskedCache])
    True, True ->
      case fails(1) {
        True -> compact(None, 2, [AskedCache, Projected(False, None)])
        False ->
          compact(
            Some(shown(layers)),
            2,
            list.flatten([
              [AskedCache, Projected(False, None)],
              layer_projections,
            ]),
          )
      }
    False, _ -> {
      let first = [Projected(False, None), ..layer_projections]
      case fails(1), due {
        True, _ -> #(Error(Nil), [Projected(False, None)])
        False, False -> #(
          Ok(compaction.Prepared(rows(shown(layers)), None, False, 0)),
          first,
        )
        False, True -> {
          let current = case replayable {
            True -> Some(shown(layers))
            False -> None
          }
          let calls = list.append(first, [AskedCache])
          // A planned fold summarizes only through its notes layers.
          let before = Before(layers > 0, True)
          case planned, scenario.compacts {
            False, _ -> compact(current, 2, calls)
            True, Error(Nil) -> #(
              Error(Nil),
              list.append(calls, [before, Advanced]),
            )
            True, Ok(_) -> #(
              Ok(compaction.Prepared(rows(shown(layers)), None, True, 0)),
              list.flatten([
                calls,
                [before, Advanced],
                layer_compactions(scenario, current),
                [After(True)],
              ]),
            )
          }
        }
      }
    }
  }
}

fn expected_compaction(
  scenario: Scenario,
  current: Option(List(types.Input)),
  n: Int,
  before: List(Call),
) -> #(Result(Prepared, Nil), List(Call)) {
  let offered = case scenario.policy {
    Some(compaction_prompt.ReplaceSystem) -> None
    _ -> current
  }
  let summaries = list.map(purposes, Summarized(_, scenario.steer))
  let calls =
    list.flatten([
      before,
      [
        Before(True, !scenario.force || option.is_some(current)),
        Compacted(scenario.force, offered),
      ],
      summaries,
    ])
  case scenario.compacts {
    Error(Nil) -> #(Error(Nil), calls)
    Ok(changed) -> {
      let calls = list.append(calls, [Projected(False, None)])
      case list.contains(scenario.failing, n), changed {
        True, True -> #(Error(Nil), list.append(calls, [After(False)]))
        True, False -> #(Error(Nil), calls)
        False, True -> #(
          Ok(compaction.Prepared(rows(shown(scenario.layers)), None, True, 0)),
          list.flatten([
            calls,
            layer_compactions(scenario, current),
            [After(True)],
          ]),
        )
        False, False -> #(
          Ok(compaction.Prepared(rows(shown(scenario.layers)), None, False, 0)),
          list.append(
            calls,
            list.map(int_range(scenario.layers), LayerProjected),
          ),
        )
      }
    }
  }
}

/// Each layer rewriting its notes, steered by the hooks' context as the
/// strategy's own summaries are.
fn layer_compactions(
  scenario: Scenario,
  current: Option(List(types.Input)),
) -> List(Call) {
  list.flat_map(int_range(scenario.layers), fn(layer) {
    [
      LayerCompacted(layer, current),
      Summarized(compaction.NotesRewrite, scenario.steer),
    ]
  })
}

pub fn prepare_follows_its_contract_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  use scenario <- albedo_property.run(200, scenario_generator())
  let #(result, calls) = run(scenario, ledger, None)
  let #(want, want_calls) = expected(scenario)
  calls |> should.equal(want_calls)
  case result, want {
    Ok(prepared), Ok(want) -> prepared |> should.equal(want)
    Error(_), Error(Nil) -> Nil
    _, _ ->
      should.equal(result |> option.from_result, want |> option.from_result)
  }
  // A request compacts at most once.
  list.count(calls, fn(call) {
    case call {
      Compacted(..) -> True
      _ -> False
    }
  })
  |> fn(compactions) { { compactions <= 1 } |> should.be_true }
}

pub fn only_an_automatic_write_failure_can_be_deferred_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  list.each([False, True], fn(planned) {
    let due =
      Scenario(False, True, True, [], Error(Nil), 1, None, planned, False)
    let retry = compaction.Retry(fn(_) { True }, fn() { Ok(Nil) })
    let attempt = run(_, ledger, Some(retry))
    let assert #(Ok(prepared), calls) = attempt(due)
    assert !prepared.compacted
    assert prepared.rows == rows(shown(1))
    let assert Some(observation) = prepared.observation
    assert observation.status == "fold_failed"
    assert list.count(calls, fn(call) { call == Projected(False, None) }) == 2
    let assert #(Error(_), _) = attempt(Scenario(..due, failing: [2]))
    let assert #(Error(_), _) = attempt(Scenario(..due, force: True))
  })
  assert store.close(ledger) == Ok(Nil)
}

/// Both fold paths rewrite notes after the strategy's last projection.
/// Even if the rewrite crosses the trigger, report it without folding again.
pub fn finished_request_includes_rewritten_notes_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let scenario =
    Scenario(False, False, True, [], Ok(True), 1, None, False, False)
  let base = context(scenario, ledger, process.new_subject())
  let rewritten = types.User(string.repeat("n", 5000))
  let note =
    compaction.Notes(
      "notes",
      fn(_, _) { Ok(fn(prepared) { add(prepared, 0) }) },
      fn(_, _, prepared) {
        Ok(
          compaction.Prepared(..prepared, rows: [
            row.wrote(rewritten),
            ..prepared.rows
          ]),
        )
      },
    )
  let inputs = view_inputs()
  let total = base.sizing.request(rows(inputs))
  let observation =
    compaction.sized_observation(
      "fake",
      "compacted",
      "saved fold",
      "history",
      80,
      Some(1000),
      total,
      2,
      1,
    )
  let view = compaction.View(rows(inputs), Some(observation), True, 0)
  list.each([False, True], fn(planned) {
    let folds = process.new_subject()
    let strategy =
      compaction.Strategy(
        "fake",
        fn(_, _) {
          case planned {
            False -> Ok(view)
            True ->
              Ok(
                compaction.Planned(
                  rows(inputs),
                  Some(observation),
                  True,
                  0,
                  fn() {
                    process.send(folds, Nil)
                    Ok(view)
                  },
                ),
              )
          }
        },
        fn(_, _) {
          process.send(folds, Nil)
          Ok(True)
        },
        True,
        compaction.no_horizon,
      )
    let assert Ok(result) =
      compaction.prepare_with(
        strategy,
        [note],
        base,
        history(),
        compaction.no_lifecycle,
      )
    let assert Some(final) = result.observation
    let actual = base.sizing.request(rows([rewritten, ..inputs]))
    assert final.size == Some(actual)
    assert final.status == "compacted"
    assert final.trigger_tokens == Some(800)
    assert string.contains(
      compaction.describe_source(final.source, final.size),
      size.describe_total(actual),
    )
    assert process.receive(folds, 0) == Ok(Nil)
    assert process.receive(folds, 0) == Error(Nil)
  })
}
