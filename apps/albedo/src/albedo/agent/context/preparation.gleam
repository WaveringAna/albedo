//// Prepares the history a turn shows its model: the active compaction
//// strategy's projection of it, folded first when a fold is due.

import albedo/agent/context/compaction_hooks
import albedo/agent/context/provider_request
import albedo/observation/events as view
import albedo/runtime
import albedo/telemetry/metric
import albedo/telemetry/metrics
import albedo_model as types
import albedo_process/local
import albedo_sdk/compaction
import albedo_sdk/compaction/row
import albedo_sdk/extension
import albedo_sdk/hook
import albedo_sdk/projection
import albedo_sdk/python_repair
import albedo_sdk/transcript
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// What preparing a history takes from whoever drives the turn.
pub type Preparation {
  Preparation(
    host: runtime.Runtime,
    /// The session's composition: its strategy, hooks and compaction policy.
    kernel: runtime.Prepared,
    model: String,
    profile: String,
    /// The route compaction weighs and replay items are projected for.
    upstream: extension.Upstream,
    /// The system prompt the request carries.
    instructions: String,
    /// How many older inputs the history leaves out, which its counts include.
    omitted: Int,
    summarize: fn(compaction.SummaryRequest) ->
      Result(compaction.Summary, compaction.SummaryError),
    /// Whether the provider still caches the last request's prefix.
    cached: fn() -> Bool,
    sizing: compaction.Sizing,
    retry: Option(compaction.Retry),
    publish: fn(view.Event) -> Bool,
    report: fn(compaction.ProgressUpdate) -> Nil,
    /// Answers a PreCompact hook's question about the fold it starts.
    ask: fn(compaction.Folding, String) -> Result(String, String),
  )
}

/// `entries`, oldest first, as the strategy projects them. A fold runs first
/// when one is due, and always when `trigger` is not `Automatic`.
pub fn prepare(
  from: Preparation,
  entries: List(transcript.Entry),
  trigger: hook.CompactionTrigger,
) -> Result(compaction.Prepared, String) {
  let lifecycle =
    compaction_hooks.lifecycle(
      compaction_hooks.Session(from.kernel, from.publish, from.report),
      trigger,
      from.omitted + list.length(entries),
      from.ask,
    )
  use observed <- measure_fold(trigger, lifecycle)
  runtime.prepare_view_scoped(
    from.host,
    from.kernel,
    from.model,
    provider_request.request_source(from.upstream, from.model),
    Some(from.upstream),
    from.instructions,
    from.summarize,
    entries,
    trigger != hook.Automatic,
    from.report,
    fn(rows) {
      rows
      |> list.reverse
      |> list.map(fn(row: transcript.SourcedEntry) {
        transcript.Entry(..row.entry, source: Some(row.source))
      })
      |> projection.entries_for_model(
        from.profile,
        from.upstream.protocol,
        replay_repair,
      )
      // The projection answers newest first, as the session keeps history.
      |> result.try(fn(entries) { row.history(list.reverse(entries)) })
    },
    from.cached,
    Some(from.sizing),
    fn(strategy, layers, context, history) {
      compaction.prepare_attempt(
        strategy,
        layers,
        context,
        history,
        observed,
        from.retry,
      )
    },
  )
  |> result.map(fn(prepared) {
    compaction.Prepared(
      ..prepared,
      observation: option.map(prepared.observation, fn(observation) {
        compaction.Observation(
          ..observation,
          before_items: option.map(observation.before_items, int.add(
            _,
            from.omitted,
          )),
        )
      }),
    )
  })
}

// The SDK calls before synchronously at most once per preparation, including
// planned folds. Only changed folds get after, and preparation can still fail
// after a commit. Scope the start to this call so a projection alone never
// produces an outcome, even after a failed or nested preparation.
fn measure_fold(
  trigger: hook.CompactionTrigger,
  lifecycle: compaction.Lifecycle,
  run: fn(compaction.Lifecycle) -> Result(compaction.Prepared, String),
) -> Result(compaction.Prepared, String) {
  use <- bool.lazy_guard(!metrics.enabled(), fn() { run(lifecycle) })
  let start = local.key("albedo/context/preparation/fold", Nil)
  use <- local.with_value(start, None)
  let answer =
    run(
      compaction.Lifecycle(
        before: fn(folding) {
          local.put(start, metrics.timer())
          metrics.count(case trigger {
            hook.Automatic -> metric.CompactionAutomatic
            hook.Manual -> metric.CompactionManual
            hook.Overflow -> metric.CompactionOverflow
          })
          lifecycle.before(folding)
        },
        after: fn(folding, committed) {
          metrics.count(metric.CompactionCommitted)
          lifecycle.after(folding, committed)
        },
      ),
    )
  case option.flatten(local.get(start)) {
    None -> Nil
    Some(at) -> {
      metrics.elapsed(metric.Compaction, Some(at))
      metrics.count(case answer {
        // The native loop can keep going with a fresh projection after a
        // failed automatic fold. That is not a successful no-op.
        Error(_)
        | Ok(compaction.Prepared(
            observation: Some(compaction.Observation(status: "fold_failed", ..)),
            ..,
          )) -> metric.CompactionFailed
        Ok(compaction.Prepared(compacted: True, ..)) -> metric.CompactionChanged
        Ok(_) -> metric.CompactionUnchanged
      })
    }
  }
  answer
}

/// The repair the host applies to each replay item before a model sees it:
/// the items it projects from a transcript and the calls a turn sends back.
/// Every session runs the python tool, so it is the python tool's
/// (`sdk/python_repair`).
pub fn replay_repair(item: types.ReplayItem) -> types.ReplayItem {
  python_repair.replay_item(item)
}
