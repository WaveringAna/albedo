//// The visual trigger is hard to isolate end to end: rendering a due archive
//// requires the optional native renderer. Projecting tests the decision itself.

import albedo/agent/model_loop/measured
import albedo/assembly/composition/extensions
import albedo/runtime
import albedo/session/session_fixture
import albedo_ext_snapcompact/extension as snapcompact
import albedo_model as types
import albedo_model/size
import albedo_sdk/compaction
import albedo_sdk/compaction/row
import albedo_sdk/extension
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should

pub fn visual_trigger_prefers_provider_count_test() -> Nil {
  let snap = snapcompact.extension()
  let assert Ok(host) =
    runtime.start_with_config(
      ":memory:",
      extensions.Config([snapcompact.memory(), snap], [
        "snapcompact-memory",
        "snapcompact",
      ]),
    )
  session_fixture.initialise(host)
  session_fixture.create(host, "visual-usage", "/tmp")
  let assert [strategy] =
    list.filter_map(snap.plugins, fn(plugin) {
      case plugin {
        extension.CompactionPlugin(strategy) -> Ok(strategy)
        _ -> Error(Nil)
      }
    })
  let context =
    compaction.Context(
      "visual-usage",
      "model",
      "model",
      None,
      Some(20_000),
      False,
      fn(_) { Ok(compaction.Summary("summary", False, None)) },
      compaction.no_prior,
      types.any_images,
      fn(_) { Nil },
      compaction.unprojected,
      fn() { False },
      None,
      extension.unscoped(runtime.ledger(host)),
      compaction.estimated_sizing(
        size.Route("", "model", size.by_bytes),
        "",
        [],
      ),
      None,
      fn() { None },
    )
  let large =
    list.map([1, 2, 3], fn(_) { types.User(string.repeat("x", 40_000)) })
  let small =
    list.map([1, 2, 3], fn(_) { types.User(string.repeat("x", 4000)) })
  // Without provider numbers the estimate decides, and says so.
  let assert Ok(fallback) = strategy.project(context, rows(large))
  fallback.due |> should.be_true
  let assert Some(fallback_observation) = fallback.observation
  let assert Some(estimate) = fallback_observation.size
  { estimate.estimated > 0 } |> should.be_true
  estimate.measured |> should.equal(0)
  // A provider count decides over the estimate either way.
  let assert Ok(quiet) = strategy.project(counted(context, 1), rows(large))
  quiet.due |> should.be_false
  let assert Some(observation) = quiet.observation
  observation.size |> should.equal(Some(size.Total(1, True, 0, None)))
  let assert Ok(due) = strategy.project(counted(context, 16_000), rows(small))
  due.due |> should.be_true
  let assert Some(high_observation) = due.observation
  high_observation.size |> should.equal(Some(size.Total(16_000, True, 0, None)))
  // No rolling extension is installed. Snapcompact's text route must still
  // reach the fallback table that snapcompact-memory set up.
  let text_only =
    compaction.Context(
      ..context,
      images: types.ImageLimits(..context.images, max_images: Some(0)),
      storage: extension.session_storage_of(
        snap,
        runtime.ledger(host),
        context.session,
      ),
    )
  let assert Ok(_) = strategy.project(text_only, rows(small))
  check_layered_usage(strategy, context, large)
  check_layered_usage(strategy, text_only, large)
  runtime.stop(host)
}

/// `context` with every request counted at `tokens` by the provider.
fn counted(context: compaction.Context, tokens: Int) -> compaction.Context {
  compaction.Context(
    ..context,
    sizing: compaction.Sizing(..context.sizing, request: fn(_) {
      size.total([size.Measured(tokens, size.CountEndpoint)])
    }),
  )
}

/// The provider measured a request with notes. Only a genuinely changed
/// prefix should fall back to the large estimate and reach the trigger.
fn rows(inputs: List(types.Input)) -> List(compaction.Row) {
  list.map(inputs, row.wrote)
}

fn check_layered_usage(
  strategy: compaction.Strategy,
  context: compaction.Context,
  history: List(types.Input),
) -> Nil {
  let fold = types.User("previous fold")
  let note = types.User("saved notes")
  let reported =
    measured.of_reply(
      Some(types.Usage(900, 100, None, None, None, None, None)),
      [fold, note, ..history],
    )
  let sizing =
    compaction.Sizing(..context.sizing, request: fn(rows) {
      let inputs = compaction.row_inputs(rows)
      measured.request_size(
        None,
        reported,
        inputs,
        fn(rest) { size.Estimated(list.length(rest), size.Calibrated(1000)) },
        fn() {
          let estimate = context.sizing.request(rows)
          size.Estimated(estimate.estimated, size.Calibrated(1000))
        },
      )
    })
  let context =
    compaction.Context(..context, sizing:, prior: fn(inputs) {
      Ok(compaction.Prior([row.wrote(fold)], inputs, Some(0)))
    })
  let layer =
    compaction.Notes(
      "saved",
      fn(_, _) {
        Ok(fn(prepared: compaction.Prepared) {
          let #(folds, tail) = list.split(prepared.rows, prepared.folds)
          compaction.Prepared(
            ..prepared,
            rows: list.append(folds, [row.wrote(note), ..tail]),
          )
        })
      },
      fn(_, _, _) { Error("must not compact") },
    )
  let next = list.append(history, [types.User("new")])
  let next_rows = rows(next)
  let assert Ok(shown) =
    compaction.prepare(strategy, [layer], context, next_rows)
  assert compaction.row_inputs(shown.rows) == [fold, note, ..next]
  let assert Some(observation) = shown.observation
  let assert Some(total) = observation.size
  assert total.measured == 1000
  assert total.estimated == 1
  let assert Ok(changed) = compaction.project(strategy, [], context, next_rows)
  let assert Some(observation) = changed.observation
  let assert Some(total) = observation.size
  assert total.measured == 0
  assert total.estimated > 20_000
}
