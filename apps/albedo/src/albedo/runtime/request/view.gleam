//// The compaction view behind one request: what the active strategy is given
//// to weigh and rewrite a session's history.

import albedo/assembly/composition/composition
import albedo/assembly/composition/selection
import albedo/records/history/conversation
import albedo/records/storage/sessions/session_configuration
import albedo/runtime/request/clip_cost
import albedo/runtime/request/route as request_route
import albedo/runtime/state as runtime_state
import albedo_model as types
import albedo_protect
import albedo_sdk/compaction
import albedo_sdk/compaction/row
import albedo_sdk/extension
import albedo_sdk/history as sdk_history
import albedo_sdk/store
import albedo_sdk/transcript
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// Runs `view` with the active strategy over `history`; without a strategy
/// the history is the request. `history_upper` bounds the canonical rows a
/// strategy reads back.
pub fn scoped(
  ledger: store.Store,
  prepared: runtime_state.Prepared,
  model: String,
  source: String,
  route: Option(extension.Upstream),
  instructions: String,
  summarize: fn(compaction.SummaryRequest) ->
    Result(compaction.Summary, compaction.SummaryError),
  history: List(transcript.Entry),
  force: Bool,
  compacting: fn(compaction.ProgressUpdate) -> Nil,
  project: compaction.Project,
  replayable: fn() -> Bool,
  sizing: Option(compaction.Sizing),
  history_upper: Option(Int),
  view: fn(
    compaction.Strategy,
    List(compaction.Notes),
    compaction.Context,
    List(compaction.Row),
  ) -> Result(compaction.Prepared, String),
) -> Result(compaction.Prepared, String) {
  let enabled = composition.extensions(prepared.composition)
  let #(endpoint, info, images) = case route {
    Some(upstream) -> #(
      extension.clean_endpoint(upstream.endpoint),
      upstream.model_info,
      upstream.images,
    )
    None -> #(None, None, types.any_images)
  }
  use window <- result.try(session_configuration.context_window(
    ledger,
    prepared.id,
  ))
  use history <- result.try(row.history(history))
  case extension.compaction(enabled) {
    None if force -> Error("no compaction strategy is enabled")
    None -> Ok(compaction.Prepared(history, None, False, 0))
    Some(strategy) -> {
      let strategy =
        compaction.with_prompt_policy(strategy, prepared.compaction_policy)
      let context =
        compaction.Context(
          prepared.id,
          model,
          source,
          capacity(model, info),
          window,
          force,
          summarize,
          compaction.compose_prior(
            list.filter(extension.folds(enabled), fn(folds) {
              !list.contains(folds.owners, strategy.name)
            }),
            ledger,
            prepared.id,
            project,
          ),
          images,
          compacting,
          project,
          replayable,
          None,
          extension.unscoped(ledger),
          option.lazy_unwrap(sizing, fn() {
            compaction.estimated_sizing(
              clip_cost.route(option.unwrap(endpoint, ""), model, images),
              instructions,
              composition.definitions(prepared.composition),
            )
          }),
          Some(canonical_prefix(ledger, prepared.id, history_upper, _)),
          fn() { prefix_revision(ledger, prepared.id, history_upper) },
        )
      let layers = case strategy.notes {
        True -> extension.notes(enabled)
        False -> []
      }
      // A strategy that raises fails the turn the way one returning an error
      // does, naming itself, rather than killing the turn's process.
      albedo_protect.guarded(fn() { view(strategy, layers, context, history) })
      |> result.map_error(fn(error) {
        "compaction " <> strategy.name <> ": " <> error
      })
    }
  }
}

fn capacity(
  model: String,
  info: Option(extension.ModelInfo),
) -> Option(compaction.Capacity) {
  use tokens <- option.map(selection.window(model, info))
  case info {
    None -> compaction.Capacity(tokens, "compact-at")
    Some(info) -> catalog_capacity(info, tokens)
  }
}

fn catalog_capacity(
  info: extension.ModelInfo,
  tokens: Int,
) -> compaction.Capacity {
  let source = request_route.catalogued(info)
  let raised = selection.raised_window(info)
  let source = case raised == info.context_tokens {
    True -> source
    False -> source <> "; cap raised"
  }
  let source = case Some(tokens) == raised {
    True -> source
    False -> source <> "; compact-at"
  }
  compaction.Capacity(tokens, source)
}

fn canonical_prefix(
  ledger: store.Store,
  session: String,
  upper: Option(Int),
  users: Int,
) -> Result(List(compaction.Row), String) {
  let storage = extension.unscoped(ledger)
  use snapshot <- result.try(sdk_history.snapshot(storage, session))
  use acc <- result.try(
    sdk_history.fold_sources(
      storage,
      snapshot,
      0,
      option.unwrap(upper, snapshot.upper),
      #(users, []),
      fn(acc, row) {
        let #(remaining, entries) = acc
        let input = row.entry.input
        let entry = transcript.Entry(..row.entry, source: Some(row.source))
        case compaction.is_user(input), remaining {
          True, 0 -> transcript.Stop(acc)
          True, _ -> transcript.Continue(#(remaining - 1, [entry, ..entries]))
          False, _ -> transcript.Continue(#(remaining, [entry, ..entries]))
        }
      },
    ),
  )
  row.history(list.reverse(acc.1))
}

/// an image fit changes earlier rows without moving this number
@internal
pub fn prefix_revision(
  ledger: store.Store,
  session: String,
  upper: Option(Int),
) -> Option(Int) {
  case upper, conversation.fitted_from(ledger, session, 0) {
    None, Ok(False) ->
      conversation.prefix_revision(ledger, session, 9_223_372_036_854_775_807)
      |> option.from_result
    _, _ -> None
  }
}
