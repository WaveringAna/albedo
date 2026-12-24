//// Incremental summary + recap + tail request projection.
//// Durable transcripts are inputs only: this module stores projection state separately.

import albedo_model as types
import albedo_model/size
import albedo_rolling/generated/sql/state_sql
import albedo_sdk/compaction
import albedo_sdk/compaction/row
import albedo_sdk/image_codec
import albedo_sdk/settings
import albedo_sdk/storage
import albedo_sdk/tool
import albedo_sqlite
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

const recap_messages = 3

const empty_summary = "summarizer returned an empty summary"

const recap_chars_per_message = 400

pub type Config {
  Config(
    context_window_tokens: Option(Int),
    trigger_percent: Int,
    tail_percent: Int,
  )
}

type State {
  State(summary: String, cut: compaction.Cut)
}

/// The parts of a rolling projection and the request they build.
type View {
  View(
    summary: List(compaction.Row),
    recap: List(compaction.Row),
    tail: List(compaction.Row),
    rows: List(compaction.Row),
  )
}

/// A saved row. With `cut_prefix` on `cut_hash`, `cutoff` counts user
/// messages; a row without it predates that and counts items under one source.
type Row =
  state_sql.LoadStateRow

/// A saved state that still matches this history, split at its cut.
type Resumed {
  Resumed(
    state: State,
    evicted: List(compaction.Row),
    tail: List(compaction.Row),
  )
}

const cut_prefix = "users:"

fn window() -> settings.Setting(Option(Int)) {
  settings.optional_whole(
    "contextWindowTokens",
    "context window",
    "Tokens compaction measures against when the session sets no window of its own. Unset uses the model catalog's window.",
    1,
    100_000_000,
  )
}

fn trigger() -> settings.Setting(Int) {
  settings.whole(
    "triggerPercent",
    "trigger",
    "Compact when a request reaches this percent of the window.",
    80,
    1,
    99,
  )
}

fn tail() -> settings.Setting(Int) {
  settings.whole(
    "tailPercent",
    "verbatim tail",
    "Percent of the window kept word for word after a compaction. Must be below the trigger.",
    25,
    1,
    98,
  )
}

pub fn config_section() -> settings.Section(Config) {
  settings.section(
    "rolling",
    "rolling summary compaction",
    settings.Context,
    [
      settings.field(window()),
      settings.field(trigger()),
      settings.field(tail()),
    ],
    {
      use capacity <- settings.value(window())
      use trigger <- settings.value(trigger())
      use tail <- settings.value(tail())
      decode.success(Config(capacity, trigger, tail))
    },
    validate_config,
  )
}

fn load_config() -> Result(Config, String) {
  settings.load_section(config_section())
}

/// The tables rolling creates. Rolling declares them, and snapcompact's text
/// fallback reaches them through this module.
pub const tables = ["rolling_compaction_state"]

/// The owner of rolling's tables. The strategy and `initialise` run their
/// SQL under the owner's handle, which `storage.as_owner` gives a caller
/// that declares `extension.FeaturePlugin(rolling.owner())`.
pub fn owner() -> storage.Owner {
  storage.owned_by("rolling", tables)
}

/// The owner's handle for a caller's, for the state of `session`, or of no
/// session (`storage.as_owner`).
fn owned(
  caller: storage.Storage,
  session: Option(String),
) -> Result(storage.Storage, String) {
  storage.as_owner(caller, owner(), session)
}

/// The rolling strategy under the saved settings, for a strategy that falls
/// back to text for a model without image input.
pub fn with_settings() -> compaction.Strategy {
  strategy(load_config)
}

/// The strategy under the settings `resolve` answers per request.
pub fn strategy(
  resolve: fn() -> Result(Config, String),
) -> compaction.Strategy {
  compaction.Strategy(
    "rolling",
    fn(context, history) {
      use config <- result.try(resolve())
      project(config, context, history)
    },
    fn(context, history) {
      use config <- result.try(resolve())
      compact(config, context, history)
    },
    True,
    compaction.no_horizon,
  )
}

/// The saved summary, recap, and tail this history still matches, or the
/// history itself, and whether it reached the trigger. A saved row the
/// history no longer matches is ignored here and replaced by the next
/// compaction.
fn project(
  config: Config,
  context: compaction.Context,
  history: List(compaction.Row),
) -> Result(compaction.View, String) {
  use prior <- result.try(context.prior(history))
  let compaction.Prior(folds, rest, _) = prior
  let carries_folds = folds != []
  let history = list.append(folds, rest)
  use own <- result.try(owned(context.storage, Some(context.session)))
  use saved <- result.try(load_state(own, context.session))
  let #(resumed, invalidated) = resume(saved, context.source, history)
  let current = projection(resumed, history)
  let folded = case resumed {
    None -> list.length(folds)
    Some(_) -> list.length(current.summary) + list.length(current.recap)
  }
  let total = compaction.projected_size(context.sizing, current.rows, folded)
  let measured = size.total_tokens(total)
  let view = fn(status, source, capacity, due) {
    let history_source = history_description(status, carries_folds)
    compaction.View(
      current.rows,
      Some(compaction.sized_observation(
        "rolling",
        status,
        source,
        history_source,
        config.trigger_percent,
        capacity,
        total,
        list.length(history),
        list.length(current.rows),
      )),
      due,
      folded,
    )
  }
  case
    compaction.effective_window(config.context_window_tokens, context, history)
  {
    None ->
      // Without a window there is no threshold to compare, but a saved
      // projection is still the user's standing instruction: honor it.
      Ok(view(
        projection_status(resumed, "unknown"),
        "no configured or catalogued context window",
        None,
        False,
      ))
    Some(compaction.Capacity(capacity, capacity_source)) -> {
      let over =
        compaction.triggered(
          False,
          measured,
          Some(capacity),
          config.trigger_percent,
        )
      // Only a request over its trigger has to fit what compaction can shrink
      // to; sizing the prompt alone asks the provider again.
      use _ <- result.try(case over {
        True -> compaction.fits_prompt(context, capacity)
        False -> Ok(Nil)
      })
      let due = case over {
        False -> False
        True ->
          compaction_due(
            context,
            config,
            prior,
            folds,
            history,
            resumed,
            capacity,
            measured,
          )
      }
      let source = case invalidated {
        True ->
          "window from "
          <> capacity_source
          <> "; transcript changed under the saved cut; saved projection ignored"
        False -> "window from " <> capacity_source
      }
      let source = case over && !due {
        True -> source <> "; no whole history unit can leave the verbatim tail"
        False -> source
      }
      Ok(view(
        case over && !due {
          True -> "window_too_small"
          False -> projection_status(resumed, "not_needed")
        },
        source,
        Some(capacity),
        due,
      ))
    }
  }
}

fn history_description(status: String, carries_folds: Bool) -> String {
  case status, carries_folds {
    "compacted", True ->
      "durable transcript through stored folds, rolling summary, recent user recap, and verbatim tail"
    "compacted", False ->
      "durable transcript through rolling summary + recent user recap + verbatim tail"
    _, True ->
      "durable transcript through stored folds and verbatim tail; rolling observation attached"
    _, False -> "durable transcript; rolling compaction observation attached"
  }
}

fn projection_status(resumed: Option(Resumed), when_absent: String) -> String {
  // A saved projection this history still matches is already a compaction.

  case resumed {
    Some(_) -> "compacted"
    None -> when_absent
  }
}

fn compaction_due(
  context: compaction.Context,
  config: Config,
  prior: compaction.Prior,
  folds: List(compaction.Row),
  history: List(compaction.Row),
  resumed: Option(Resumed),
  capacity: Int,
  measured: Int,
) -> Bool {
  let remaining = case resumed {
    Some(Resumed(tail:, ..)) -> tail
    None -> history
  }
  let budget =
    compaction.tail_budget(capacity, measured, False, config.tail_percent)
  let rows = list.append(folds, prior.rest)
  let remaining_rows =
    list.drop(rows, list.length(history) - list.length(remaining))
  let #(evicted, _) =
    compaction.split_sized_rows(remaining_rows, budget, context.sizing)
  evicted != []
}

/// Summarizes what leaves the request into the saved summary and saves the
/// new cut, keeping a verbatim tail within the tail budget.
fn compact(
  config: Config,
  context: compaction.Context,
  history: List(compaction.Row),
) -> Result(Bool, String) {
  let compaction.Context(session:, model:, source:, force:, summarize:, ..) =
    context
  use prior <- result.try(context.prior(history))
  let compaction.Prior(folds, rest, _) = prior
  let history = list.append(folds, rest)
  use compaction.Capacity(capacity, _) <- result.try(option.to_result(
    compaction.effective_window(config.context_window_tokens, context, history),
    "no configured or catalogued context window to compact against",
  ))
  // A forced compaction without a window compacts against the request's own
  // size, which holds the prompt by construction.
  use _ <- result.try(case force {
    True -> Ok(Nil)
    False -> compaction.fits_prompt(context, capacity)
  })
  use own <- result.try(owned(context.storage, Some(session)))
  use saved <- result.try(load_state(own, session))
  let #(previous_summary, evicted) = case resume(saved, source, history) {
    #(Some(Resumed(state, evicted, _)), _) -> #(Some(state.summary), evicted)
    #(None, _) -> #(None, [])
  }
  let rows = list.append(folds, prior.rest)
  let remaining_rows = list.drop(rows, list.length(evicted))
  // Forced, the tail is a share of what the history itself holds.
  let tail_budget =
    compaction.tail_budget(
      capacity,
      size.total_tokens(size.total(context.sizing.rows(rows))),
      force,
      config.tail_percent,
    )
  let #(newly_evicted_rows, tail_rows) =
    compaction.split_sized_rows(remaining_rows, tail_budget, context.sizing)
  use _ <- result.try(compaction.require(
    history != [],
    "cannot compact an empty conversation",
  ))
  use _ <- result.try(compaction.require(
    newly_evicted_rows != [],
    "cannot compact further without splitting the newest conversation/tool unit",
  ))
  let chunks =
    compaction.chunk_sized_rows(
      newly_evicted_rows,
      int.max(1000, capacity / 2),
      context.sizing,
    )
  context.compacting(compaction.StageStarted(
    compaction.Summarizing,
    Some(list.length(chunks)),
  ))
  use summary <- result.try(summarize_chunks(
    summarize,
    model,
    previous_summary,
    chunks,
    int.min(2048, int.max(128, capacity / 10)),
    context.compacting,
  ))
  let evicted = list.append(evicted, newly_evicted_rows)
  let next = view_of(summary, tail_rows, evicted)
  // The fit guarantee belongs to a real window; a forced compaction's
  // synthetic window is a tail budget, so the projection always saves.
  use _ <- result.try(compaction.require(
    size.total_tokens(context.sizing.request(next.rows)) < capacity || force,
    "summary, recap, and indivisible recent tail do not fit the context window",
  ))
  use _ <- result.try(save_state(
    own,
    session,
    State(summary, compaction.cut_of(compaction.row_inputs(evicted))),
  ))
  Ok(True)
}

pub fn validate_config(config: Config) -> Result(Config, String) {
  compaction.validate_window(
    "rolling",
    config.context_window_tokens,
    config.trigger_percent,
    config.tail_percent,
  )
  |> result.replace(config)
}

pub fn initialise(caller: storage.Storage) -> Result(Nil, String) {
  use own <- result.try(owned(caller, None))
  storage.query(own, state_sql.initialise_schema(db: _))
}

/// Deletes saved rolling state on the session deletion transaction, or skips
/// when the rolling storage table has not been installed yet.
pub fn forget_session(
  db: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  use installed <- result.try(state_sql.has_rolling_table(db:))
  case installed {
    [1] -> state_sql.delete_session(db:, session:)
    [0] -> Ok(Nil)
    _ -> Error("could not inspect installed rolling storage")
  }
}

/// Discard a saved summary on the transcript's rewind connection. A replay
/// can match the old user fingerprint with different answers.
pub fn truncate(
  db: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  forget_session(db, session)
}

fn load_state(
  ledger: storage.Storage,
  session: String,
) -> Result(Option(Row), String) {
  storage.reading(ledger, state_sql.load_state(db: _, session: session))
  |> albedo_sqlite.optional_first
}

/// Folds evicted history into the summary one chunk at a time, so a long
/// eviction, such as a large window's history before a switch to a smaller
/// model, never asks the summarizer for more than half its window.
fn summarize_chunks(
  summarize: fn(compaction.SummaryRequest) ->
    Result(compaction.Summary, compaction.SummaryError),
  model: String,
  previous: Option(String),
  chunks: List(List(compaction.Row)),
  max_output_tokens: Int,
  progress: fn(compaction.ProgressUpdate) -> Nil,
) -> Result(String, String) {
  use summary <- result.try(
    list.try_fold(chunks, previous, fn(previous, chunk) {
      summarize(compaction.SummaryRequest(
        model,
        previous,
        chunk,
        max_output_tokens,
        compaction.summary_instructions,
        None,
        compaction.HistorySummary,
      ))
      |> result.map(fn(summary) { string.trim(summary.text) })
      |> result.map_error(fn(error) { error.reason })
      |> result.try(fn(value) {
        use _ <- result.try(compaction.require(value != "", empty_summary))
        progress(compaction.StepCompleted)
        Ok(Some(value))
      })
    }),
  )
  option.to_result(summary, empty_summary)
}

fn projection(resumed: Option(Resumed), history: List(compaction.Row)) -> View {
  case resumed {
    None -> View([], [], history, history)
    Some(Resumed(State(summary, _), evicted, tail)) ->
      view_of(summary, tail, evicted)
  }
}

/// The saved summary as a model input, a recap of the last user messages it
/// evicted, and the verbatim tail they sit before. Both change only when
/// compaction runs, so the request prefix stays cached between compactions.
fn view_of(
  summary: String,
  tail: List(compaction.Row),
  evicted: List(compaction.Row),
) -> View {
  let folded = [
    row.wrote(types.User(
      "[older conversation summary; model-generated]\n"
      <> summary
      <> "\n[end older conversation summary]",
    )),
  ]
  let recap = list.map(recap(evicted), row.wrote)
  View(folded, recap, tail, list.append(folded, list.append(recap, tail)))
}

fn recap(evicted: List(compaction.Row)) -> List(types.Input) {
  let excerpts =
    evicted
    |> list.map(row.input)
    |> list.filter_map(fn(input) {
      case input {
        types.User(text) -> Ok(tool.excerpt(text, recap_chars_per_message))
        types.UserImage(text, images) ->
          Ok(
            tool.excerpt(text, recap_chars_per_message)
            <> compaction.media_notes(images),
          )
        _ -> Error(Nil)
      }
    })
    |> list.reverse
    |> list.take(recap_messages)
    |> list.reverse
  case excerpts {
    [] -> []
    values -> [
      types.User(
        "[latest summarized user excerpts; verbatim and possibly truncated]\n--- user excerpt ---\n"
        <> string.join(values, "\n--- user excerpt ---\n")
        <> "\n[end latest summarized user excerpts]",
      ),
    ]
  }
}

/// The saved state this history still matches, and whether a saved row was
/// invalidated. A legacy row validates the way it was written, by item count
/// under one source; it resumes as a user-message cut, which the next
/// compaction saves in its place.
fn resume(
  saved: Option(Row),
  source: String,
  history: List(compaction.Row),
) -> #(Option(Resumed), Bool) {
  case saved {
    None -> #(None, False)
    Some(state_sql.LoadStateRow(summary, cutoff, cut_hash)) ->
      case string.split_once(cut_hash, cut_prefix) {
        Ok(#("", fingerprint)) -> {
          let state = State(summary, compaction.Cut(cutoff, fingerprint))
          resume_cut(state, history)
        }
        _ -> resume_legacy(summary, cutoff, cut_hash, source, history)
      }
  }
}

fn resume_cut(
  state: State,
  history: List(compaction.Row),
) -> #(Option(Resumed), Bool) {
  case compaction.resume(compaction.row_inputs(history), state.cut) {
    Ok(#(evicted, _)) -> {
      let #(evicted_rows, tail_rows) = list.split(history, list.length(evicted))
      #(Some(Resumed(state, evicted_rows, tail_rows)), False)
    }
    Error(Nil) -> #(None, True)
  }
}

fn resume_legacy(
  summary: String,
  cutoff: Int,
  cut_hash: String,
  source: String,
  history: List(compaction.Row),
) -> #(Option(Resumed), Bool) {
  let history_inputs = compaction.row_inputs(history)
  let #(evicted_inputs, tail_inputs) = list.split(history_inputs, cutoff)
  let matches =
    list.length(evicted_inputs) == cutoff
    && {
      compaction.fingerprint(#(source, evicted_inputs)) == cut_hash
      // A hash saved before images were stored covered their
      // payload bytes; checking it reads them.
      || has_images(evicted_inputs)
      && image_codec.legacy_fingerprint(#(source, evicted_inputs))
      == Ok(cut_hash)
    }
  let #(evicted, tail) = list.split(history, cutoff)
  case matches, tail_inputs {
    True, [types.User(_), ..] | True, [types.UserImage(_, _), ..] -> {
      let state = State(summary, compaction.cut_of(evicted_inputs))
      #(Some(Resumed(state, evicted, tail)), False)
    }
    _, _ -> #(None, True)
  }
}

fn has_images(inputs: List(types.Input)) -> Bool {
  list.any(inputs, fn(input) {
    case input {
      types.UserImage(..) -> True
      types.ToolOutput(images: [_, ..], ..) -> True
      _ -> False
    }
  })
}

fn save_state(
  ledger: storage.Storage,
  session: String,
  state: State,
) -> Result(Nil, String) {
  storage.writing(ledger, state_sql.save_state(
    db: _,
    session: Some(session),
    summary: state.summary,
    users: state.cut.users,
    source_hash: cut_prefix <> state.cut.fingerprint,
  ))
}
