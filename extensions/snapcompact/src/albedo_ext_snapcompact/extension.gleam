//// Compaction that archives discarded history as rendered bitmap frames the
//// vision stack reads directly, instead of a lossy summary. Frames are X11
//// 8x13 pixel-font text through the local albedo-render binary, cached in
//// `snapcompact_frames` keyed by geometry and content, so re-preparing a
//// request re-renders nothing. Frames assume the model accepts image input;
//// disable via settings for text-only models.

import albedo_clock
import albedo_ext_snapcompact/generated/sql/extension_sql
import albedo_sqlite

import albedo_bytes
import albedo_bytes/digest
import albedo_bytes/scalars
import albedo_ext_snapcompact/transcript
import albedo_ext_snapcompact/transfer
import albedo_file
import albedo_model as types
import albedo_model/refusal
import albedo_model/size
import albedo_rolling as rolling
import albedo_sdk/compaction
import albedo_sdk/compaction/row
import albedo_sdk/extension
import albedo_sdk/follow
import albedo_sdk/log
import albedo_sdk/renderer
import albedo_sdk/settings
import albedo_sdk/storage
import albedo_sdk/transcript as sdk_transcript
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

const default_trigger_percent = 80

/// Kept verbatim after a compaction: a small tail leaves the window to the
/// archive and to new turns.
const default_tail_percent = 10

/// The archive's share of the window, at the estimated cost of a full frame.
const default_archive_percent = 20

/// Frames the archive keeps at most. oh-my-pi sizes this to ~400k tokens of
/// high-res frames under Anthropic's 100-image request cap.
const max_frames = 80

/// Inline base64 frame data one request may carry: gateways fail opaquely
/// once a request carries a few MB. A frame is about 50 KB. A provider whose
/// vision profile says it takes uploads is exempt.
const frame_data_budget = 3_000_000

const frame_data_estimate = 50_000

/// Characters per archive page handed to another strategy as a text fold.
const fold_page_cells = 6000

const result_chars = 1600

/// An output this short stays whole: pointing at it would save nothing.
const whole_result_chars = 200

const message_chars = 8000

const call_args_chars = 1500

/// Cached frames unreferenced this long are pruned at startup, through the
/// created_at index.
const frame_retention_ms = 2_592_000_000

const truncation_note =
  "The conversation above this message was truncated; its earlier history could not be archived."

const description =
  "History archived as rendered bitmap frames the vision stack reads directly"

/// U+2588 FULL BLOCK: the cell that stands for a newline in the archive.
const newline_cell = "\u{2588}"

/// Typed messages get at most one frame in this many.
const typed_share = 4

const dropped_mark = "¶cut: the rest of the history here was dropped"

/// The archive is only text, and a user row that opens any other way counts as
/// typed.
const generated_openings = [
  "<mail ", "<system-note", "<system-notice>", "<event ", "<question-request ",
  "[scheduled ", "[webhook ", "[mcp:",
]

/// Renders every chunk in one renderer run, so the font is parsed once, and
/// answers `#(width, height, decoded_bytes, base64)` per frame in order. The
/// renderer reads `NN.txt` inputs in name order and writes `out/snap-N.png`,
/// reporting one `image PATH WxH` line per frame.
fn render_frames(
  chunks: List(String),
  advance: Int,
  pitch: Int,
  width: Int,
) -> Result(List(#(Int, Int, Int, String)), String) {
  use scratch <- renderer.in_scratch(
    "albedo-snapcompact-",
    "frame rendering failed",
  )
  let out = albedo_file.join(scratch, "out")
  use _ <- result.try(
    renderer.make_directory(out)
    |> result.replace_error("frame rendering failed"),
  )
  use _ <- result.try(write_render_inputs(scratch, chunks))
  let args = [
    "--snapcompact-dir",
    scratch,
    "--out",
    out,
    "--advance",
    int.to_string(advance),
    "--pitch",
    int.to_string(pitch),
    "--width",
    int.to_string(width),
  ]
  use output <- result.try(renderer.run(args))
  frames_from(output, list.length(chunks))
}

/// The frames a renderer report names, which must be one per chunk: a
/// report with fewer would drop archived text without saying so.
@internal
pub fn frames_from(
  output: BitArray,
  chunks: Int,
) -> Result(List(#(Int, Int, Int, String)), String) {
  use frames <- result.try(collect_frames(output, []))
  case list.length(frames) == chunks {
    True -> Ok(frames)
    False -> Error("frame rendering failed")
  }
}

/// Writes each chunk as `NN.txt` in `scratch`, ordered for the renderer.
@internal
pub fn write_render_inputs(
  scratch: String,
  chunks: List(String),
) -> Result(Nil, String) {
  // Names sort in chunk order: two digits, more when there are more chunks.
  let digits =
    int.max(2, string.code_unit_size(int.to_string(list.length(chunks))))
  list.index_map(chunks, fn(chunk, index) {
    let name = string.pad_start(int.to_string(index + 1), digits, "0")
    renderer.write_input(albedo_file.join(scratch, name <> ".txt"), chunk)
  })
  |> result.all
  |> result.replace(Nil)
  |> result.replace_error("frame rendering failed")
}

fn collect_frames(
  output: BitArray,
  frames: List(#(Int, Int, Int, String)),
) -> Result(List(#(Int, Int, Int, String)), String) {
  case output {
    <<>> ->
      case frames {
        [] -> Error("the renderer produced no frames")
        _ -> Ok(list.reverse(frames))
      }
    _ -> {
      let #(line, rest, more) = split_line(output, 0)
      case renderer.parse_line(line), more {
        renderer.Image(path, width, height), _ ->
          case albedo_file.read(path) {
            Ok(png) ->
              collect_frames(rest, [
                #(
                  width,
                  height,
                  bit_array.byte_size(png),
                  bit_array.base64_encode(png, True),
                ),
                ..frames
              ])
            Error(Nil) -> Error("the renderer produced no frame file")
          }
        renderer.Unparseable, _ -> Error("unparseable renderer output")
        // A blank line before more output was never part of the report.
        renderer.Blank, True -> Error("frame rendering failed")
        renderer.Blank, False -> collect_frames(<<>>, frames)
      }
    }
  }
}

/// The bytes before the first newline at or after `at`, the bytes after it,
/// and whether there was a newline.
@internal
pub fn split_line(bytes: BitArray, at: Int) -> #(BitArray, BitArray, Bool) {
  case bit_array.slice(bytes, at, 1) {
    Ok(<<"\n">>) ->
      case bytes {
        <<line:bytes-size(at), "\n", rest:bytes>> -> #(line, rest, True)
        _ -> #(bytes, <<>>, False)
      }
    Ok(_) -> split_line(bytes, at + 1)
    Error(Nil) -> #(bytes, <<>>, False)
  }
}

/// One frame rendered now, for tests: `Ok(#(width, height, base64))`.
pub fn render_frame_test(
  text: String,
  advance: Int,
  pitch: Int,
  width: Int,
) -> Result(#(Int, Int, String), String) {
  render_frames([text], advance, pitch, width)
  |> result.map(fn(frames) {
    case frames {
      [#(width, height, _, data)] -> #(width, height, data)
      _ -> #(0, 0, "")
    }
  })
}

fn sha256(data: String) -> String {
  digest.sha256(<<data:utf8>>) |> digest.hex
}

pub type Config {
  Config(
    context_window_tokens: Option(Int),
    trigger_percent: Int,
    tail_percent: Int,
    archive_percent: Int,
    max_frames: Option(Int),
  )
}

pub type Shape {
  Shape(advance: Int, pitch: Int, width: Int, rows: Int)
}

/// The saved archive: the normalized text of everything before `cut`, kept
/// within the frame budget, and how many characters that budget has dropped.
/// Frames are re-derived from the text, so a model switch re-renders it in
/// the new stack's shape instead of discarding it.
type Archive {
  Archive(cut: compaction.Cut, text: String, dropped: Int)
}

type FrameRow =
  extension_sql.KnownRowsRow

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
    default_trigger_percent,
    1,
    99,
  )
}

fn tail() -> settings.Setting(Int) {
  settings.whole(
    "tailPercent",
    "verbatim tail",
    "Percent of the window kept word for word after a compaction. Must be below the trigger.",
    default_tail_percent,
    1,
    98,
  )
}

fn archive() -> settings.Setting(Int) {
  settings.whole(
    "archivePercent",
    "archive",
    "Percent of the window the frame archive may take, at the estimated cost of a full frame.",
    default_archive_percent,
    1,
    99,
  )
}

fn frame_limit() -> settings.Setting(Option(Int)) {
  settings.optional_whole(
    "maxFrames",
    "frames",
    "Frames the archive keeps at most. Unset keeps up to "
      <> int.to_string(max_frames)
      <> ".",
    1,
    10_000,
  )
}

fn config_section() -> settings.Section(Config) {
  settings.section(
    "snapcompact",
    "image snapshot compaction",
    settings.Context,
    [
      settings.field(window()),
      settings.field(trigger()),
      settings.field(tail()),
      settings.field(archive()),
      settings.field(frame_limit()),
    ],
    {
      use capacity <- settings.value(window())
      use trigger <- settings.value(trigger())
      use tail <- settings.value(tail())
      use archive <- settings.value(archive())
      use frames <- settings.value(frame_limit())
      decode.success(Config(capacity, trigger, tail, archive, frames))
    },
    validate_config,
  )
}

fn load_config() -> Result(Config, String) {
  settings.load_section(config_section())
}

fn validate_config(config: Config) -> Result(Config, String) {
  case config.context_window_tokens, config.max_frames {
    Some(capacity), _ if capacity <= 0 ->
      Error("snapcompact contextWindowTokens must be positive")
    _, Some(frames) if frames <= 0 ->
      Error("snapcompact maxFrames must be positive")
    _, _ ->
      case valid_percentages(config) {
        True -> Ok(config)
        False ->
          Error(
            "snapcompact percentages must satisfy 0 < tailPercent < triggerPercent < 100 and 0 < archivePercent < 100",
          )
      }
  }
}

fn valid_percentages(config: Config) -> Bool {
  config.trigger_percent > 0
  && config.trigger_percent < 100
  && config.tail_percent > 0
  && config.tail_percent < config.trigger_percent
  && config.archive_percent > 0
  && config.archive_percent < 100
}

/// The strategy reads its settings at each projection and compaction, never
/// at declaration, so edits apply without a daemon restart and a setting
/// that fails validation fails the request that reads it.
pub fn extension() -> extension.Extension {
  extension.Extension(
    "snapcompact",
    description,
    ["snapcompact-memory"],
    [
      extension.SettingsPlugin(settings.declaration(config_section())),
      extension.FeaturePlugin(rolling.owner()),
      extension.CompactionPlugin(strategy_with(load_config)),
    ],
    extension.no_initialise,
    tables: tables,
    uses: [],
  )
}

/// The saved archive and the transcript binding stay available after a switch
/// to another strategy, which reads the archive as text folds.
pub fn memory() -> extension.Extension {
  extension.Extension(
    "snapcompact-memory",
    "Read the snapcompact archive and the transcript rows it covers",
    [],
    [
      extension.FeaturePlugin(rolling.owner()),
      extension.TransferPlugin(transfer.adapter()),
      extension.CleanPlugin(forget_session),
      extension.FollowPlugin(fn(context, change) {
        case change {
          // The user-only cut can match again after replay with new replies.
          follow.Truncated(session, _) -> forget_session(context.db, session)
          follow.Forked(..)
          | follow.WorktreeRemoved(..)
          | follow.WorktreeCreated -> Ok(Nil)
        }
      }),
      extension.ToolPlugin(
        extension.ToolContribution(
          ..extension.empty_tool_contribution,
          instructions: "Earlier conversation may be archived as rendered frames or serialized text; the durable transcript keeps every row. await transcript.grep(pattern, limit=10, offset=0, after_seq=None, before_seq=None) finds a case-insensitive literal term in the text of messages and tool calls, oldest first (limit at most 20), naming each row's seq and kind; the cell that runs it is not counted. await transcript.read(seq, through=None, offset=0, limit=4000) reads rows as text from seq on, each starting with a `[row #N · timestamp]` header, through that row when given; offset and limit count characters (limit at most 8000) and next_offset continues the page. await transcript.ask(question, row=None, max_chars=1600) returns only the numbered lines that answer a question, from one row or, without row, from the whole transcript: ask before reading whole rows. Image payloads stay in the transcript.",
          python_modules: ["transcript"],
          routes: transcript.routes(),
        ),
      ),
      extension.FoldPlugin(compaction.ScopedFolds(
        "snapcompact",
        ["snapcompact"],
        // The archive cut is counted in user messages, which no provider's
        // conversion changes.
        fn(scope, session, _, history) { stored_prior(scope, session, history) },
      )),
    ],
    initialise,
    tables: tables,
    uses: [],
  )
}

/// Deletes a session's archive, or nothing when the archive table was never
/// created: `snapcompact` creates it, and `snapcompact-memory` can be
/// installed without it, so its cleanup and followers must not fail a
/// session deletion or a truncation.
fn forget_session(
  db: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  use installed <- result.try(archive_installed(db))
  case installed {
    True -> extension_sql.delete_session(db: db, session: session)
    False -> Ok(Nil)
  }
}

fn archive_installed(db: sqlight.Connection) -> Result(Bool, String) {
  case extension_sql.has_archive_table(db: db) {
    Ok([present]) -> Ok(present == 1)
    Ok(_) -> Error("could not inspect installed snapcompact storage")
    Error(error) -> Error(error)
  }
}

/// The archive as folds for another strategy: readable text pages, oldest
/// first, and the history after the archive's cut.
fn stored_prior(
  scope: storage.Storage,
  session: String,
  history: List(compaction.Row),
) -> Result(compaction.Prior, String) {
  use saved <- result.try(load_archive(scope, session))
  case
    option.then(saved, fn(archive) {
      compaction.resume(compaction.row_inputs(history), archive.cut)
      |> result.map(fn(split) { #(archive, split.0, split.1) })
      |> option.from_result
    })
  {
    Some(#(archive, evicted, _)) -> {
      let pages = paginate_cells(archive.text, fold_page_cells)
      let total = int.to_string(list.length(pages))
      let folds =
        list.index_map(pages, fn(page, index) {
          row.wrote(types.User(
            "[snapcompact archive page "
            <> int.to_string(index + 1)
            <> " of "
            <> total
            <> "; earlier conversation, serialized; transcript.grep and transcript.read reach the original rows]\n"
            <> string.replace(page, newline_cell, "\n"),
          ))
        })
      let #(_, rest) = list.split(history, list.length(evicted))
      Ok(compaction.Prior(folds, rest, Some(list.length(evicted))))
    }
    _ -> compaction.no_prior(history)
  }
}

/// The strategy under fixed settings, as the daemon runs it once its
/// settings are read.
pub fn configured_strategy(config: Config) -> compaction.Strategy {
  strategy_with(fn() { Ok(config) })
}

/// The strategy under the settings `resolve` answers per compaction.
fn strategy_with(
  resolve: fn() -> Result(Config, String),
) -> compaction.Strategy {
  compaction.Strategy(
    "snapcompact",
    fn(context, history) {
      use valid <- result.try(result.try(resolve(), validate_config))
      case compaction.reads_images(context) {
        False -> text_project(context, history)
        True -> visual_project(valid, context, history)
      }
    },
    fn(context, history) {
      use valid <- result.try(result.try(resolve(), validate_config))
      case compaction.reads_images(context) {
        False -> rolling.with_settings().compact(context, history)
        True -> visual_compact(valid, context, history)
      }
    },
    True,
    compaction.no_horizon,
  )
}

/// The tables snapcompact-memory keeps: frames cached by
/// content, and each session's archive. Rolling's tables stay rolling's.
pub const tables = ["snapcompact_frames", "snapcompact_archive"]

/// The text fallback keeps its summary in rolling's tables, which rolling
/// creates under its own handle.
fn initialise(setup: extension.Setup) -> Result(Nil, String) {
  use _ <- result.try(rolling.initialise(setup.storage))
  storage.query(setup.storage, fn(db) {
    use _ <- result.try(extension_sql.initialise_schema(db: db))
    // A failed prune only costs disk space, never a turn.
    let _pruned =
      extension_sql.prune_frames(
        db: db,
        cutoff: albedo_clock.system_ms() - frame_retention_ms,
      )
    Ok(Nil)
  })
}

/// A model without image input cannot read frames: rolling's text summary
/// stands in, and the frame archive waits for a model that reads images.
fn text_project(
  context: compaction.Context,
  history: List(compaction.Row),
) -> Result(compaction.View, String) {
  use view <- result.try(rolling.with_settings().project(context, history))
  Ok(compaction.View(
    rows: view.rows,
    due: view.due,
    folds: view.folds,
    observation: option.map(view.observation, fn(observed) {
      compaction.Observation(
        ..observed,
        strategy: "snapcompact",
        source: "model reads no image input; rolling text compaction: "
          <> observed.source,
      )
    }),
  ))
}

/// One request's archive against its history: the saved archive this history
/// still matches, the history after it, and the budgets that decide how much
/// of that history ages into it. Reading it renders nothing.
type Survey {
  Survey(
    folds: List(compaction.Row),
    folded: List(compaction.Row),
    previous: Option(Archive),
    evicted: List(compaction.Row),
    rest: List(compaction.Row),
    tail: List(compaction.Row),
    shape: Shape,
    limit: Int,
    capacity: Option(Int),
  )
}

/// The request a survey shows: the archive's frames ahead of its tail, the
/// view's status, its measured size, and how many leading inputs are folds
/// that change only when the archive does.
type Shown {
  Shown(
    current: List(compaction.Row),
    status: String,
    total: size.Total,
    folds: Int,
  )
}

fn survey(
  config: Config,
  context: compaction.Context,
  history: List(compaction.Row),
) -> Result(Survey, String) {
  // Other strategies' folds are already summaries: they stay as text ahead
  // of the archive, so the frame budget only ever drops raw rows.
  use prior <- result.try(context.prior(history))
  let compaction.Prior(folds, folded, _) = prior
  use saved <- result.try(load_archive(context.storage, context.session))
  // An archive this history no longer matches is ignored until the next
  // compaction replaces it.
  let resumed =
    option.then(saved, fn(archive) {
      compaction.resume(compaction.row_inputs(folded), archive.cut)
      |> result.map(fn(split) {
        let #(evicted_rows, tail_rows) =
          list.split(folded, list.length(split.0))
        #(archive, evicted_rows, tail_rows)
      })
      |> option.from_result
    })
  let shape = fit(shape(context.images.vision.geometry), context.images)
  // The session's window, then this strategy's setting, then the catalog's,
  // as every strategy reads them.
  let capacity =
    compaction.effective_window(config.context_window_tokens, context, folded)
    |> option.map(fn(capacity) { capacity.tokens })
  let limit = frame_budget(config, shape, context.images, capacity)
  let #(previous, evicted, tail) = case resumed {
    None -> #(None, [], folded)
    Some(#(archive, evicted, tail)) -> #(Some(archive), evicted, tail)
  }
  Ok(Survey(
    folds:,
    folded:,
    previous:,
    evicted:,
    rest: list.drop(folded, list.length(folded) - list.length(tail)),
    tail:,
    shape:,
    limit:,
    capacity:,
  ))
}

/// The request `survey` shows, rendering any archive frames not cached yet.
fn shown(context: compaction.Context, survey: Survey) -> Shown {
  let #(current, status) = case survey.previous {
    None -> #(survey.folded, "not_needed")
    Some(archive) ->
      view(context.storage, survey.shape, survey.limit, archive, survey.tail)
  }
  let folds =
    list.length(survey.folds) + list.length(current) - list.length(survey.tail)
  Shown(
    current:,
    status:,
    total: compaction.projected_size(
      context.sizing,
      list.append(survey.folds, current),
      folds,
    ),
    folds:,
  )
}

/// How many tokens of the newest history stay verbatim: a share of the
/// window, or of what the request holds when forced or when no window is
/// known. Only those two measure the request, so a due compaction does not
/// render the archive a second time.
fn tail_budget(
  config: Config,
  context: compaction.Context,
  survey: Survey,
  measured: fn() -> Int,
) -> Int {
  case survey.capacity, context.force {
    Some(tokens), False ->
      compaction.tail_budget(tokens, tokens, False, config.tail_percent)
    Some(tokens), True ->
      compaction.tail_budget(tokens, measured(), True, config.tail_percent)
    None, _ -> int.max(measured() / 4, 1000)
  }
}

/// The saved archive's frames ahead of the verbatim tail. A compaction is
/// due once the trigger is reached and more than a whole unit remains.
fn visual_project(
  config: Config,
  context: compaction.Context,
  history: List(compaction.Row),
) -> Result(compaction.View, String) {
  use survey <- result.try(survey(config, context, history))
  let current = shown(context, survey)
  let #(view, evicted, rest) = surveyed_view(config, context, survey, current)
  case view.due {
    False -> Ok(view)
    True ->
      Ok(
        compaction.Planned(view.rows, view.observation, True, view.folds, fn() {
          use next <- result.map(commit_survey(context, survey, evicted, rest))
          // The notes layer rewrites its saved inputs after this commit.
          let sizing = compaction.Sizing(..context.sizing, notes: [])
          let context = compaction.Context(..context, sizing:)
          let #(view, _, _) =
            surveyed_view(config, context, next, shown(context, next))
          view
        }),
      )
  }
}

fn surveyed_view(
  config: Config,
  context: compaction.Context,
  survey: Survey,
  shown: Shown,
) -> #(compaction.View, List(compaction.Row), List(compaction.Row)) {
  let measured = size.total_tokens(shown.total)
  let budget = tail_budget(config, context, survey, fn() { measured })
  let #(evicted, rest) =
    compaction.split_sized_rows(survey.rest, budget, context.sizing)
  #(
    compaction.View(
      list.append(survey.folds, shown.current),
      observation(
        shown.status,
        config,
        survey.capacity,
        compaction.row_inputs(survey.folds),
        compaction.row_inputs(survey.folded),
        compaction.row_inputs(shown.current),
        shown.total,
      ),
      compaction.triggered(
        context.force,
        measured,
        survey.capacity,
        config.trigger_percent,
      )
        && evicted != [],
      shown.folds,
    ),
    evicted,
    rest,
  )
}

fn commit_survey(
  context: compaction.Context,
  survey: Survey,
  evicted: List(compaction.Row),
  rest: List(compaction.Row),
) -> Result(Survey, String) {
  let archive =
    extend(survey.shape, survey.limit, survey.previous, survey.evicted, evicted)
  use _ <- result.map(save_archive(context.storage, context.session, archive))
  Survey(
    ..survey,
    previous: Some(archive),
    evicted: list.append(survey.evicted, evicted),
    rest:,
    tail: rest,
  )
}

/// Ages the history before the verbatim tail into the archive; answers
/// whether anything did, since a whole unit is never split.
fn visual_compact(
  config: Config,
  context: compaction.Context,
  history: List(compaction.Row),
) -> Result(Bool, String) {
  use survey <- result.try(survey(config, context, history))
  let budget =
    tail_budget(config, context, survey, fn() {
      size.total_tokens(shown(context, survey).total)
    })
  case compaction.split_sized_rows(survey.rest, budget, context.sizing) {
    #([], _) -> Ok(False)
    #(evicted, rest) ->
      commit_survey(context, survey, evicted, rest)
      |> result.map(fn(_) { True })
  }
}

/// The archive after `newly_evicted` ages into it: the previous kept text,
/// then the new history, bounded again to the frame budget.
fn extend(
  shape: Shape,
  limit: Int,
  previous: Option(Archive),
  evicted: List(compaction.Row),
  newly_evicted: List(compaction.Row),
) -> Archive {
  let fresh = normalize(list.map(newly_evicted, archived_input))
  let #(text, dropped) = case previous {
    Some(archive) -> #(archive.text <> newline_cell <> fresh, archive.dropped)
    None -> #(fresh, 0)
  }
  let #(text, trimmed) = bound(shape, limit, text)
  Archive(
    compaction.cut_of(list.append(
      compaction.row_inputs(evicted),
      compaction.row_inputs(newly_evicted),
    )),
    text,
    dropped + trimmed,
  )
}

/// A long tool output archives as its size and its row, which
/// `transcript.ask` and `transcript.read` take.
fn archived_input(evicted: compaction.Row) -> types.Input {
  case row.input(evicted), row.entry(evicted).source {
    types.ToolOutput(id, output, images), Some(sdk_transcript.SourceRef(_, seq))
    -> {
      let size = scalars.length(output)
      case size > whole_result_chars {
        True ->
          types.ToolOutput(
            id,
            int.to_string(size) <> " characters, row " <> int.to_string(seq),
            images,
          )
        False -> types.ToolOutput(id, output, images)
      }
    }
    input, _ -> input
  }
}

/// The archive as request inputs ahead of `tail`, and the view's status.
/// Rendering failure degrades to a verbatim tail, never a lost turn.
fn view(
  scope: storage.Storage,
  shape: Shape,
  limit: Int,
  archive: Archive,
  tail: List(compaction.Row),
) -> #(List(compaction.Row), String) {
  // A stack with a smaller budget than the archive was saved under reads
  // only what fits; the saved text keeps the rest for a larger one.
  let #(text, trimmed) = bound(shape, limit, archive.text)
  case frames(scope, shape, paginate(shape, text)) {
    Ok(images) -> #(
      list.append(
        list.map(archive_inputs(images, archive.dropped + trimmed), row.wrote),
        tail,
      ),
      "compacted",
    )
    Error(reason) -> {
      log.warning("snapcompact: archive withheld, frames failed: " <> reason)
      #([row.wrote(types.User(truncation_note)), ..tail], "fallback")
    }
  }
}

/// Frames per request: the provider's image budget, the inline byte budget,
/// and at most `archivePercent` of the window at the estimated cost of a
/// full frame. `maxFrames` replaces the provider caps.
fn frame_budget(
  config: Config,
  shape: Shape,
  images: types.ImageLimits,
  capacity: Option(Int),
) -> Int {
  let cap = option.lazy_unwrap(config.max_frames, fn() { provider_cap(images) })
  let cost =
    int.max(1, size.picture_tokens(shape.width, shape.rows * shape.pitch))
  case capacity {
    Some(tokens) ->
      int.clamp(tokens * config.archive_percent / 100 / cost, min: 1, max: cap)
    None -> cap
  }
}

/// The frames a provider's requests may carry. A provider that states how
/// many images a request takes keeps a tenth of them for the conversation's
/// own; otherwise its declared `frame_cap` applies. Inline frames also stay
/// within the byte budget, which a provider that takes uploads is exempt from.
fn provider_cap(limits: types.ImageLimits) -> Int {
  let images = case limits.max_images {
    Some(images) -> images - images / 10
    None -> limits.vision.frame_cap
  }
  let bytes = case limits.vision.uploaded {
    True -> max_frames
    False -> frame_data_budget / frame_data_estimate
  }
  images |> int.min(bytes) |> int.min(max_frames)
}

fn observation(
  status: String,
  config: Config,
  capacity: Option(Int),
  folds: List(types.Input),
  before: List(types.Input),
  after: List(types.Input),
  total: size.Total,
) -> Option(compaction.Observation) {
  let source = case status, folds {
    "not_needed", [] -> "durable transcript"
    "not_needed", _ -> "durable transcript through stored folds"
    _, [] ->
      "durable transcript through rendered bitmap frames and a verbatim tail"
    _, _ ->
      "durable transcript through stored folds, rendered bitmap frames, and a verbatim tail"
  }
  Some(compaction.sized_observation(
    "snapcompact",
    status,
    source,
    source,
    config.trigger_percent,
    capacity,
    total,
    list.length(before),
    list.length(after),
  ))
}

/// `shape` held inside the provider's edge: a narrower frame, or fewer rows,
/// so a frame is rendered to fit rather than scaled afterwards.
pub fn fit(shape: Shape, limits: types.ImageLimits) -> Shape {
  Shape(
    ..shape,
    width: int.min(shape.width, limits.max_edge),
    rows: int.max(1, int.min(shape.rows, limits.max_edge / shape.pitch)),
  )
}

/// Geometry per vision stack: billing mode and measured glyph legibility.
pub fn shape(geometry: types.VisionGeometry) -> Shape {
  case geometry {
    types.GeminiGeometry -> Shape(8, 22, 2048, 64)
    types.OpenaiGeometry -> Shape(8, 22, 1568, 56)
    types.AnthropicGeometry | types.DefaultGeometry -> Shape(11, 16, 1568, 44)
  }
}

/// The archive's single character stream, in the SDK's shared archive
/// format.
fn serialize(inputs: List(types.Input)) -> String {
  let format =
    sdk_transcript.archive_format(message_chars, result_chars, call_args_chars)
  inputs
  |> compaction.without_superseded
  |> list.map(sdk_transcript.format_input(_, format))
  |> list.filter(fn(line) { line != "" })
  |> string.join("\n")
}

/// Terminal escapes out, tabs expanded, and newline runs folded into
/// full-block cells: the archive is one continuous character stream that
/// wraps positionally, exactly as the reference renderer expects.
pub fn normalize(inputs: List(types.Input)) -> String {
  serialize(inputs) |> normalize_ansi
}

/// Chunks the continuous cell stream so one frame holds at most
/// `shape.rows` wrapped rows. Nonpositive advance, width or rows, or a
/// zero-cell frame, produce no pages. Malformed legacy bytes are replaced.
pub fn paginate(shape: Shape, text: String) -> List(String) {
  case shape.advance > 0 && shape.width > 0 && shape.rows > 0 {
    True -> paginate_cells(text, shape.width / shape.advance * shape.rows)
    False -> []
  }
}

fn normalize_ansi(text: String) -> String {
  normalize_bytes(bit_array.from_string(text), <<>>) |> archive_text
}

fn normalize_bytes(bytes: BitArray, output: BitArray) -> BitArray {
  case bytes {
    <<13, rest:bytes>> | <<10, rest:bytes>> ->
      normalize_bytes(skip_newlines(rest), <<output:bits, newline_cell:utf8>>)
    <<9, rest:bytes>> -> normalize_bytes(rest, <<output:bits, "    ":utf8>>)
    <<27, rest:bytes>> -> normalize_bytes(skip_escape(rest), output)
    <<scalar:utf8_codepoint, rest:bytes>> ->
      normalize_bytes(rest, <<output:bits, scalar:utf8_codepoint>>)
    <<_, rest:bytes>> -> normalize_bytes(rest, <<output:bits, "�":utf8>>)
    _ -> output
  }
}

fn skip_newlines(bytes: BitArray) -> BitArray {
  case bytes {
    <<13, rest:bytes>> | <<10, rest:bytes>> -> skip_newlines(rest)
    _ -> bytes
  }
}

// Even a nonstandard escape consumes a whole scalar, never half its UTF-8.
fn skip_scalar(bytes: BitArray) -> BitArray {
  case bytes {
    <<_:utf8_codepoint, rest:bytes>> -> rest
    <<_, rest:bytes>> -> rest
    _ -> <<>>
  }
}

fn skip_escape(bytes: BitArray) -> BitArray {
  case bytes {
    <<91, rest:bytes>> -> skip_csi(rest)
    <<93, rest:bytes>> -> skip_osc(rest)
    _ -> skip_scalar(bytes)
  }
}

fn skip_csi(bytes: BitArray) -> BitArray {
  case bytes {
    <<byte, rest:bytes>> if byte >= 64 && byte <= 126 -> rest
    <<_, rest:bytes>> -> skip_csi(rest)
    _ -> <<>>
  }
}

fn skip_osc(bytes: BitArray) -> BitArray {
  case bytes {
    <<7, rest:bytes>> -> rest
    // Retain the legacy ESC-plus-any-character terminator.
    <<27, rest:bytes>> -> skip_scalar(rest)
    <<_, rest:bytes>> -> skip_osc(rest)
    _ -> <<>>
  }
}

fn paginate_cells(text: String, per_frame: Int) -> List(String) {
  case per_frame > 0 {
    True ->
      paginate_bytes(
        bit_array.from_string(text),
        per_frame,
        per_frame,
        <<>>,
        [],
      )
    False -> []
  }
}

fn paginate_bytes(
  bytes: BitArray,
  per_frame: Int,
  remaining: Int,
  current: BitArray,
  frames: List(String),
) -> List(String) {
  case bytes, current, remaining {
    <<>>, <<>>, _ -> list.reverse(frames)
    <<>>, _, _ -> list.reverse([archive_text(current), ..frames])
    _, _, 0 ->
      paginate_bytes(bytes, per_frame, per_frame, <<>>, [
        archive_text(current),
        ..frames
      ])
    <<scalar:utf8_codepoint, rest:bytes>>, _, _ ->
      paginate_bytes(
        rest,
        per_frame,
        remaining - 1,
        <<current:bits, scalar:utf8_codepoint>>,
        frames,
      )
    <<_, rest:bytes>>, _, _ ->
      paginate_bytes(
        rest,
        per_frame,
        remaining - 1,
        <<current:bits, "�":utf8>>,
        frames,
      )
    _, _, _ -> paginate_bytes(<<>>, per_frame, remaining, current, frames)
  }
}

// Both scanners emit only complete scalars, replacing malformed legacy bytes.
fn archive_text(bytes: BitArray) -> String {
  albedo_bytes.utf8_lossy(bytes)
}

/// Keeps archive text within `limit` frames: the first frame, where the
/// session's task was set, and the newest after it. Whole frames between them
/// drop, so the kept frames stay aligned (and cached) across compactions. What
/// the person typed in them stays, in frames of its own after the first.
/// Answers the kept text and how many characters were dropped.
pub fn bound(shape: Shape, limit: Int, text: String) -> #(String, Int) {
  let pages = paginate(shape, text)
  let over = list.length(pages) - limit
  case over > 0 {
    False -> #(text, 0)
    True -> {
      let #(head, rest) = list.split(pages, int.min(limit - 1, 1))
      let typed = typed_frames(shape, rest, over, 0, limit / typed_share)
      let newest = list.drop(rest, over + list.length(typed))
      let kept = string.concat(list.flatten([head, typed, newest]))
      #(kept, scalars.length(text) - scalars.length(kept))
    }
  }
}

/// Frames of typed messages push out more pages, which can hold typed messages
/// too.
fn typed_frames(
  shape: Shape,
  pages: List(String),
  over: Int,
  frames: Int,
  most: Int,
) -> List(String) {
  let typed =
    list.take(pages, over + frames)
    |> string.concat
    |> typed_messages
    |> typed_pages(shape, _, most)
  case list.length(typed) > frames {
    True -> typed_frames(shape, pages, over, list.length(typed), most)
    False -> typed
  }
}

fn typed_pages(
  shape: Shape,
  messages: List(String),
  most: Int,
) -> List(String) {
  let cells = shape.width / int.max(1, shape.advance) * shape.rows
  let room = most * cells - scalars.length(dropped_mark)
  let #(kept, used) =
    list.reverse(messages)
    |> list.fold(#([], 0), fn(sofar, message) {
      let message = message <> newline_cell
      let used = sofar.1 + scalars.length(message)
      case used > room {
        True -> sofar
        False -> #([message, ..sofar.0], used)
      }
    })
  case kept {
    [] -> []
    _ -> {
      let used = used + scalars.length(dropped_mark)
      // Whole frames keep the ones after them aligned (and cached).
      let padding = { cells - used % cells } % cells
      paginate(
        shape,
        string.concat(kept) <> dropped_mark <> string.repeat(" ", padding),
      )
    }
  }
}

fn typed_messages(text: String) -> List(String) {
  string.split(newline_cell <> text, newline_cell <> "¶")
  |> list.drop(1)
  |> list.filter(fn(event) {
    string.starts_with(event, "user: ")
    && !list.any(generated_openings, fn(opening) {
      string.starts_with(event, "user: " <> opening)
    })
  })
  |> list.map(fn(event) { "¶" <> event })
}

/// Renders or reuses frames for each chunk, keyed by geometry and content so
/// an unchanged chunk never re-renders. Missing chunks render in one
/// subprocess; known rows serve metadata only and the payload reads lazily
/// at request time.
fn frames(
  scope: storage.Storage,
  shape: Shape,
  chunks: List(String),
) -> Result(List(types.Image), String) {
  let keyed = list.map(chunks, fn(chunk) { #(chunk_key(shape, chunk), chunk) })
  let keys =
    list.map(keyed, fn(kv) { kv.0 })
    |> json.array(json.string)
    |> json.to_string
  let known =
    storage.reading(scope, extension_sql.known_rows(db: _, keys: keys))
    |> result.unwrap([])
    |> rows_by_key
  let missing = list.filter(keyed, fn(kv) { !dict.has_key(known, kv.0) })
  use rendered <- result.try(case missing {
    [] -> Ok([])
    _ ->
      render_frames(
        list.map(missing, fn(kv) { kv.1 }),
        shape.advance,
        shape.pitch,
        shape.width,
      )
  })
  let fresh =
    list.map2(missing, rendered, fn(kv, frame) {
      let #(width, height, bytes, data) = frame
      #(
        extension_sql.KnownRowsRow(kv.0, sha256(data), width, height, bytes),
        data,
      )
    })
  // A failed cache write only costs a re-render next request.
  let _cached = case fresh {
    [] -> Nil
    _ ->
      storage.query(scope, fn(db) {
        list.each(fresh, fn(cached) {
          let #(row, data) = cached
          let _inserted =
            extension_sql.frames(
              db: db,
              key: Some(row.key),
              hash: row.hash,
              data: data,
              width: row.width,
              height: row.height,
              bytes: row.bytes,
              created_at: albedo_clock.system_ms(),
            )
          Nil
        })
        Nil
      })
  }
  let rows =
    dict.merge(known, rows_by_key(list.map(fresh, fn(cached) { cached.0 })))
  use kv <- list.try_map(keyed)
  use row <- result.try(
    dict.get(rows, kv.0)
    |> result.replace_error("frame row missing after render"),
  )
  frame_image(scope, row)
}

fn rows_by_key(rows: List(FrameRow)) -> Dict(String, FrameRow) {
  list.map(rows, fn(row) { #(row.key, row) })
  |> dict.from_list
}

fn chunk_key(shape: Shape, chunk: String) -> String {
  sha256(
    int.to_string(shape.advance)
    <> "/"
    <> int.to_string(shape.pitch)
    <> "/"
    <> int.to_string(shape.width)
    <> "/"
    <> chunk,
  )
}

fn frame_image(
  scope: storage.Storage,
  row: FrameRow,
) -> Result(types.Image, String) {
  types.stored_image(
    "image/png",
    row.hash,
    // Padded base64 length derived from the decoded byte count.
    { row.bytes + 2 } / 3 * 4,
    fn() {
      storage.reading(scope, extension_sql.read_data(db: _, key: row.key))
      |> result.replace_error(Nil)
      |> albedo_sqlite.first(missing: Nil)
    },
    row.width,
    row.height,
    row.bytes,
  )
  |> result.map_error(refusal.describe)
}

fn archive_inputs(
  images: List(types.Image),
  dropped: Int,
) -> List(types.Input) {
  case images {
    [] -> []
    [first, ..rest] ->
      list.flatten([
        [types.UserImage(archive_prompt(dropped), [first])],
        list.map(rest, fn(image) { types.UserImage("", [image]) }),
        [types.User(archive_end)],
      ])
  }
}

/// After the images: a small model has forgotten how to look things up by the
/// end of them when only `archive_prompt` says it.
const archive_end =
  "The archive ends here; the conversation continues below. In it a long tool output is only its size and its row. When you need what one said, await transcript.ask(question, row), or leave out the row to ask the whole transcript. Do not go through the rows in order: transcript.read(row) is for a row an answer pointed you to and did not show enough of."

/// Rides the request prefix, so it changes only when a compaction drops more
/// history; any per-request number would invalidate the prompt cache.
fn archive_prompt(dropped: Int) -> String {
  let omitted = case dropped {
    0 -> ""
    _ ->
      " About "
      <> int.to_string(dropped)
      <> " characters of older history after the first image were dropped to fit the archive budget. Messages the user typed there follow the first image and end at ¶cut: (some may be missing). transcript.grep and transcript.read reach the original rows."
  }
  "The images below archive this session's earlier conversation verbatim, as dense fixed-width text a vision model reads directly. Read them like a transcript: each event starts after a solid black block cell, marked ¶user:, ¶ai:, ¶out, or ¶turn:; `[image h w]` notes where a picture was shown. Text wraps at the frame edge."
  <> omitted
}

/// The session's saved archive. Another strategy's folds read it through
/// `snapcompact-memory`, which may run where the archive table was never
/// created: there is no archive then.
fn load_archive(
  scope: storage.Storage,
  session: String,
) -> Result(Option(Archive), String) {
  storage.reading(scope, fn(db) {
    use installed <- result.try(archive_installed(db))
    case installed {
      False -> Ok([])
      True -> extension_sql.load_archive(db: db, session: session)
    }
  })
  |> result.map(
    list.map(_, fn(row) {
      Archive(compaction.Cut(row.users, row.fingerprint), row.text, row.dropped)
    }),
  )
  |> albedo_sqlite.optional_first
}

fn save_archive(
  scope: storage.Storage,
  session: String,
  archive: Archive,
) -> Result(Nil, String) {
  storage.writing(scope, extension_sql.save_archive(
    db: _,
    session: Some(session),
    users: archive.cut.users,
    fingerprint: archive.cut.fingerprint,
    text: archive.text,
    dropped: archive.dropped,
  ))
}
