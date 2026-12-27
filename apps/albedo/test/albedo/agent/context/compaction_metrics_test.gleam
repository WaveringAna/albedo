//// A projection alone is not a fold, and a committed fold can still fail
//// preparation. Only the running preparation sees both the SDK lifecycle and
//// the final answer. A scripted strategy needs neither a kernel nor a model.

import albedo/agent/context/preparation
import albedo/agent/model_loop/responding_test
import albedo/observation/metrics_fixture
import albedo/telemetry/metric
import albedo_model/size
import albedo_sdk/compaction
import albedo_sdk/extension
import albedo_sdk/hook
import gleam/option.{None, Some}

fn plugin() -> extension.Extension {
  let strategy =
    compaction.Strategy(
      "fixture",
      fn(context, rows) {
        let quiet = compaction.View(rows, None, False, 0)
        case context.model {
          "projection-fails" -> Error("projection failed")
          "planned" ->
            Ok(compaction.Planned(rows, None, True, 0, fn() { Ok(quiet) }))
          "due" | "fold-fails" -> Ok(compaction.View(rows, None, True, 0))
          _ -> Ok(quiet)
        }
      },
      fn(context, _) {
        case context.model {
          "fold-fails" -> Error("fold failed")
          "projection-fails" -> Ok(True)
          _ -> Ok(False)
        }
      },
      False,
      compaction.no_horizon,
    )
  extension.Extension(
    "fixture",
    "scripted folds",
    [],
    [extension.CompactionPlugin(strategy)],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

pub fn only_started_folds_record_outcomes_and_commits_survive_projection_failure_test() -> Nil {
  use state <- responding_test.with_replies([], plugin())
  let attempt = fn(trigger, model, retry) {
    preparation.prepare(
      preparation.Preparation(
        host: state.host,
        kernel: state.prepared,
        model:,
        profile: state.profile,
        upstream: state.upstream,
        instructions: "",
        omitted: 0,
        summarize: fn(_) { Error(compaction.Failed("no model")) },
        cached: fn() { False },
        sizing: compaction.estimated_sizing(
          size.Route("", model, size.by_bytes),
          "",
          [],
        ),
        retry:,
        publish: state.publish,
        report: state.report_compacting,
        ask: fn(_, _) { Error("no model") },
      ),
      [],
      trigger,
    )
  }
  let prepare = fn(trigger, model) { attempt(trigger, model, None) }
  let retry = fn(ready) {
    attempt(
      hook.Automatic,
      "fold-fails",
      Some(compaction.Retry(fn(_) { ready }, fn() { Ok(Nil) })),
    )
  }
  // Without a registry or retry policy the original error still propagates.
  let assert Error(_) = prepare(hook.Automatic, "fold-fails")

  use registry <- metrics_fixture.record()
  let count = metrics_fixture.value(registry, _)
  let samples = fn() { metrics_fixture.samples(registry, metric.Compaction) }
  let assert Ok(_) = prepare(hook.Automatic, "planned")
  assert count(metric.CompactionAutomatic) == 1
  assert count(metric.CompactionChanged) == 1
  assert count(metric.CompactionCommitted) == 1
  let assert Ok(_) = prepare(hook.Automatic, "due")
  assert count(metric.CompactionUnchanged) == 1
  let assert Error(_) = prepare(hook.Overflow, "fold-fails")
  assert count(metric.CompactionOverflow) == 1
  assert count(metric.CompactionCommitted) == 1
  assert count(metric.CompactionFailed) == 1
  assert samples() == 3

  // Neither reuse nor failure before a fold can inherit the previous start.
  let assert Ok(_) = prepare(hook.Automatic, "quiet")
  let assert Ok(_) = retry(False)
  let assert Error(_) = prepare(hook.Automatic, "projection-fails")
  assert count(metric.CompactionAutomatic) == 2
  assert samples() == 3

  let assert Error(_) = prepare(hook.Manual, "projection-fails")
  assert count(metric.CompactionManual) == 1
  assert count(metric.CompactionCommitted) == 2
  assert count(metric.CompactionFailed) == 2
  assert count(metric.CompactionChanged) == 1
  assert count(metric.CompactionUnchanged) == 1
  assert samples() == 4

  // Reprojection lets the native turn continue, but the fold still failed.
  let assert Ok(compaction.Prepared(
    observation: Some(compaction.Observation(status: "fold_failed", ..)),
    ..,
  )) = retry(True)
  assert count(metric.CompactionAutomatic) == 3
  assert count(metric.CompactionCommitted) == 2
  assert count(metric.CompactionFailed) == 3
  assert count(metric.CompactionUnchanged) == 1
  assert samples() == 5
}
