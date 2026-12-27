//// The yearly wrapped: a stored snapshot of a year's stats report and its
//// kaomoji tally, and whether the person has seen it. A background job
//// computes the snapshot, because the tally reads every assistant message
//// of the year. A read starts the job when the year has no snapshot for the
//// client's clock or the one it has is more than a day old; the daemon also
//// starts it on its own through December, so the first client to ask usually
//// finds it ready. The job waits for the backfill of older history first,
//// and a read says which of the two it is waiting on and how far it has got.
//// See robot-docs/stats.md.

import albedo/generated/sql/records/usage/wrapped_sql
import albedo/records/storage/migrations/stats_hours
import albedo/records/usage/kaomoji
import albedo/records/usage/stats.{type Contributions}
import albedo_clock
import albedo_env/log
import albedo_process
import albedo_protect
import albedo_sdk/message_content
import albedo_sdk/store
import albedo_sdk/transcript_codec as codec
import albedo_sqlite
import albedo_wire/common
import albedo_wire/usage as wire
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result

const day_ms = 86_400_000

/// A year is offered unprompted once it has this many days with a turn.
const fewest_active_days = 14

/// A job that has not finished in this long is taken to have died with no
/// one to record it, and a read may start another.
const job_expiry_ms = 21_600_000

/// After a failed job, reads answer `failed` for this long before one tries
/// again.
const failure_quiet_ms = 3_600_000

/// Transcript rows per read of the kaomoji scan.
const scan_rows = 256

/// The scan's pause between reads, which leaves the readers and schedulers
/// to requests: about a second per hundred thousand rows.
const scan_pause_ms = 2

/// The scan records how far it has got once per this many rows.
const progress_rows = 4096

/// How often the job looks whether the backfill has finished.
const gathering_poll_ms = 500

const most_kaomoji = 10

/// The wrapped state of `year` for a client whose clock is `offset_minutes`
/// ahead of UTC, starting the job that computes its snapshot when it has none
/// fresh for that clock.
pub fn state(
  ledger: store.Store,
  contributions: Contributions,
  now_ms: Int,
  year: Int,
  offset_minutes: Int,
) -> Result(wire.WrappedState, String) {
  use row <- result.try(
    store.reading(ledger, wrapped_sql.snapshot(db: _, year:))
    |> result.map(list.first),
  )
  use seen_at <- result.try(
    store.reading(ledger, wrapped_sql.seen(db: _, year:))
    |> result.map(list.first),
  )
  use active <- result.try(stats.active_days(ledger, year, offset_minutes))
  use gathering <- result.try(store.reading(ledger, stats_hours.progress))
  let status = case row {
    Ok(row) -> status(row, now_ms, year, offset_minutes)
    Error(Nil) -> Stale
  }
  let status = case status {
    Stale -> start(ledger, contributions, now_ms, year, offset_minutes)
    status -> status
  }
  let snapshot = option.from_result(row)
  Ok(
    wire.WrappedState(
      year:,
      status: case status {
        Ready -> wire.WrappedStateStatusReady
        Failed(_) -> wire.WrappedStateStatusFailed
        Computing | Stale -> wire.WrappedStateStatusComputing
      },
      available: active >= fewest_active_days
        && now_ms >= december_first(year, offset_minutes),
      seen: result.is_ok(seen_at),
      seen_at: option.from_result(seen_at)
        |> option.map(albedo_clock.format_rfc3339),
      computed_at: option.then(snapshot, fn(row) { row.computed_at })
        |> option.map(albedo_clock.format_rfc3339),
      report: option.then(snapshot, fn(row) { row.report })
        |> option.then(fn(text) {
          json.parse(text, report_decoder()) |> option.from_result
        }),
      kaomoji: option.then(snapshot, fn(row) { row.kaomoji })
        |> option.then(fn(text) {
          json.parse(text, tally_decoder()) |> option.from_result
        }),
      failure: case status {
        Failed(detail) ->
          Some(common.SafeReason(code: "wrapped_failed", detail: detail))
        _ -> None
      },
      progress: case status {
        Computing | Stale -> Some(progress(gathering, snapshot))
        Ready | Failed(_) -> None
      },
    ),
  )
}

/// What a computing job waits on: the backfill while it runs, then its own
/// scan, whose total is 0 until the job has counted the rows.
fn progress(
  gathering: option.Option(stats_hours.Gathering),
  snapshot: option.Option(wrapped_sql.SnapshotRow),
) -> wire.WrappedProgress {
  case
    gathering,
    option.map(snapshot, fn(row) { #(row.job_done, row.job_total) })
  {
    Some(gathering), _ ->
      wire.WrappedProgress(
        wire.WrappedProgressPhaseGathering,
        gathering.done,
        gathering.total,
      )
    None, Some(#(Some(done), Some(total))) ->
      wire.WrappedProgress(wire.WrappedProgressPhaseCounting, done, total)
    None, _ -> wire.WrappedProgress(wire.WrappedProgressPhaseCounting, 0, 0)
  }
}

/// Records that `year`'s wrapped was shown. The first call keeps its time.
pub fn mark_seen(
  ledger: store.Store,
  now_ms: Int,
  year: Int,
) -> Result(Nil, String) {
  store.writing(ledger, wrapped_sql.mark_seen(db: _, year:, now: now_ms))
}

/// Forgets that `year`'s wrapped was shown.
pub fn clear_seen(ledger: store.Store, year: Int) -> Result(Nil, String) {
  store.writing(ledger, wrapped_sql.clear_seen(db: _, year:))
}

/// At startup: no job survives a restart, so none is running.
pub fn recover(ledger: store.Store) -> Result(Nil, String) {
  store.writing(ledger, wrapped_sql.release_jobs)
}

/// From 1 December in the daemon's own clock, makes sure the current year's
/// snapshot is being kept fresh, so a client usually finds it ready.
pub fn prepare(
  ledger: store.Store,
  contributions: Contributions,
  now_ms: Int,
) -> Nil {
  let local = albedo_clock.local_parts(now_ms)
  let #(year, month, _) = local.date
  case month {
    12 ->
      case state(ledger, contributions, now_ms, year, local.offset_minutes) {
        Ok(_) -> Nil
        Error(reason) -> log.warning("wrapped preparation failed: " <> reason)
      }
    _ -> Nil
  }
}

type Status {
  Ready
  Computing
  Failed(String)
  /// No fresh snapshot and no job: one should start.
  Stale
}

fn status(
  row: wrapped_sql.SnapshotRow,
  now_ms: Int,
  year: Int,
  offset_minutes: Int,
) -> Status {
  let running = case row.job_started_at {
    Some(started) -> started > now_ms - job_expiry_ms
    None -> False
  }
  let fresh = case row.report, row.computed_at {
    Some(_), Some(at) ->
      row.utc_offset_minutes == offset_minutes
      && {
        at > now_ms - day_ms
        // Made after the year ended, it is final.
        || at >= stats.window(Some(year), offset_minutes).until
      }
    _, _ -> False
  }
  let failed = case row.failed_at, row.failure, row.job_offset {
    Some(at), Some(detail), Some(offset)
      if at > now_ms - failure_quiet_ms && offset == offset_minutes
    -> Some(detail)
    _, _, _ -> None
  }
  case running, fresh, failed {
    True, _, _ -> Computing
    False, True, _ -> Ready
    False, False, Some(detail) -> Failed(detail)
    False, False, None -> Stale
  }
}

/// Claims the year's job and starts it, or finds another already running.
fn start(
  ledger: store.Store,
  contributions: Contributions,
  now_ms: Int,
  year: Int,
  offset_minutes: Int,
) -> Status {
  case
    store.writing(ledger, wrapped_sql.claim(
      db: _,
      year:,
      offset: offset_minutes,
      now: now_ms,
      expired: now_ms - job_expiry_ms,
    ))
  {
    Ok([_]) -> {
      let job =
        process.spawn_unlinked(fn() {
          compute(ledger, contributions, now_ms, year, offset_minutes)
        })
      // The job reads the store on its own schedule.
      let _registered =
        store.stop_before_close(ledger, fn() {
          albedo_process.unlink_and_kill(job)
        })
      Computing
    }
    Ok(_) -> Computing
    Error(reason) -> Failed(reason)
  }
}

/// Computes the snapshot claimed at `started` and records it, or records why
/// it failed. Runs at low priority, so it yields to every request.
fn compute(
  ledger: store.Store,
  contributions: Contributions,
  started: Int,
  year: Int,
  offset_minutes: Int,
) -> Nil {
  albedo_process.lower_priority()
  let computed =
    albedo_protect.guarded(fn() {
      // The report's counts are whole only once the backfill is done.
      use _ <- result.try(await_gathering(ledger))
      use total <- result.try(
        store.reading(ledger, wrapped_sql.count_rows)
        |> albedo_sqlite.first(missing: "transcript unreadable"),
      )
      let record = fn(done) {
        let recorded =
          store.writing(ledger, wrapped_sql.record_progress(
            db: _,
            done: int.min(done, total),
            total:,
            year:,
            started:,
          ))
        case recorded {
          Ok(Nil) -> Nil
          Error(reason) -> log.warning("wrapped progress: " <> reason)
        }
      }
      record(0)
      use report <- result.try(stats.report(
        ledger,
        contributions,
        albedo_clock.system_ms(),
        Some(year),
        offset_minutes,
      ))
      use tally <- result.map(tally(
        ledger,
        stats.window(Some(year), offset_minutes),
        record,
      ))
      #(report, tally)
    })
  let now = albedo_clock.system_ms()
  let recorded = case computed {
    Ok(#(report, tally)) ->
      store.writing(ledger, wrapped_sql.finish(
        db: _,
        offset: offset_minutes,
        now:,
        report: wire.encode_stats_report(report) |> json.to_string,
        kaomoji: wire.encode_wrapped_kaomoji_tally(tally) |> json.to_string,
        year:,
        started:,
      ))
    Error(reason) -> {
      log.warning(
        "wrapped for " <> int.to_string(year) <> " failed: " <> reason,
      )
      store.writing(ledger, wrapped_sql.fail(
        db: _,
        now:,
        failure: reason,
        year:,
        started:,
      ))
    }
  }
  case recorded {
    Ok(Nil) -> Nil
    Error(reason) -> log.warning("wrapped was not recorded: " <> reason)
  }
}

/// Waits until the backfill has counted every older row.
fn await_gathering(ledger: store.Store) -> Result(Nil, String) {
  use gathering <- result.try(store.reading(ledger, stats_hours.progress))
  case gathering {
    None -> Ok(Nil)
    Some(_) -> {
      albedo_clock.sleep(gathering_poll_ms)
      await_gathering(ledger)
    }
  }
}

/// The kaomoji of every assistant message written in `window`, reading the
/// transcript in order a batch of rows at a time and passing `record` the
/// rows read so far every `progress_rows`.
fn tally(
  ledger: store.Store,
  window: stats.Window,
  record: fn(Int) -> Nil,
) -> Result(wire.WrappedKaomojiTally, String) {
  use last <- result.try(
    store.reading(ledger, wrapped_sql.last_seq)
    |> albedo_sqlite.first(missing: "transcript unreadable"),
  )
  use counted <- result.map(case last {
    Some(last) -> scan(ledger, window, Scan(0, 0, last, record), kaomoji.new())
    None -> Ok(kaomoji.new())
  })
  wire.WrappedKaomojiTally(
    total: counted.total,
    distinct: kaomoji.distinct(counted),
    top: kaomoji.top(counted, most_kaomoji)
      |> list.map(fn(entry) {
        wire.WrappedKaomoji(kaomoji: entry.0, count: entry.1)
      }),
  )
}

/// Where the scan is: the last row it read, how many it has read, the row it
/// stops at, and where it records how far it has got.
type Scan {
  Scan(after: Int, done: Int, last: Int, record: fn(Int) -> Nil)
}

fn scan(
  ledger: store.Store,
  window: stats.Window,
  at: Scan,
  counted: kaomoji.Tally,
) -> Result(kaomoji.Tally, String) {
  use rows <- result.try(
    store.reading(ledger, wrapped_sql.assistant_rows(
      db: _,
      since: window.since,
      until: window.until,
      after: at.after,
      last: at.last,
      limit: scan_rows,
    )),
  )
  let counted =
    list.fold(rows, counted, fn(counted, row) {
      case row.payload {
        Some(payload) ->
          // Only text is read, so no stored image is ever loaded.
          case codec.unpack(payload, fn(_) { Error(Nil) }) {
            Ok(input) ->
              case message_content.visible_assistant_text(input) {
                Some(text) -> kaomoji.add(counted, text)
                None -> counted
              }
            Error(_) -> counted
          }
        None -> counted
      }
    })
  case list.last(rows) {
    Ok(row) -> {
      let done = at.done + list.length(rows)
      case done / progress_rows > at.done / progress_rows {
        True -> at.record(done)
        False -> Nil
      }
      albedo_clock.sleep(scan_pause_ms)
      scan(ledger, window, Scan(..at, after: row.seq, done:), counted)
    }
    Error(Nil) -> Ok(counted)
  }
}

/// The client's 1 December of `year`, as a Unix time in milliseconds.
fn december_first(year: Int, offset_minutes: Int) -> Int {
  stats.days_from_civil(year, 12, 1) * day_ms - offset_minutes * 60_000
}

// Snapshots are stored as the JSON the API sends. A snapshot that no longer
// decodes, say after the schema gained a field, reads as none, and the next
// read computes it again.

fn report_decoder() -> decode.Decoder(wire.StatsReport) {
  use generated_at <- decode.field("generated_at", decode.string)
  use utc_offset_minutes <- decode.field("utc_offset_minutes", decode.int)
  use year <- decode.field("year", decode.optional(decode.int))
  use first_activity_at <- decode.field(
    "first_activity_at",
    decode.optional(decode.string),
  )
  use totals <- decode.field("totals", totals_decoder())
  use longest_streak <- decode.field(
    "longest_streak",
    decode.optional({
      use start <- decode.field("start", decode.string)
      use end <- decode.field("end", decode.string)
      decode.success(wire.StatsStreak(start:, end:))
    }),
  )
  use busiest_day <- decode.field("busiest_day", decode.optional(day_decoder()))
  use days <- decode.field("days", decode.list(day_decoder()))
  use hours <- decode.field("hours", decode.list(decode.int))
  use punchcard <- decode.field(
    "punchcard",
    decode.list(decode.list(decode.int)),
  )
  use models <- decode.field(
    "models",
    decode.list({
      use model <- decode.field("model", decode.string)
      use calls <- decode.field("calls", decode.int)
      use output_tokens <- decode.field("output_tokens", decode.int)
      decode.success(wire.StatsModel(model:, calls:, output_tokens:))
    }),
  )
  use workspaces <- decode.field(
    "workspaces",
    decode.list({
      use path <- decode.field("path", decode.string)
      use sessions <- decode.field("sessions", decode.int)
      decode.success(wire.StatsWorkspace(path:, sessions:))
    }),
  )
  use tools <- decode.field(
    "tools",
    decode.list({
      use name <- decode.field("name", decode.string)
      use calls <- decode.field("calls", decode.int)
      decode.success(wire.StatsTool(name:, calls:))
    }),
  )
  use longest_sessions <- decode.field(
    "longest_sessions",
    decode.list({
      use id <- decode.field("id", decode.string)
      use title <- decode.field("title", decode.string)
      use created_at <- decode.field(
        "created_at",
        decode.optional(decode.string),
      )
      use rows <- decode.field("rows", decode.int)
      decode.success(wire.StatsSession(id:, title:, created_at:, rows:))
    }),
  )
  use extension_facts <- decode.field(
    "extension_facts",
    decode.list({
      use extension <- decode.field("extension", decode.string)
      use id <- decode.field("id", decode.string)
      use label <- decode.field("label", decode.string)
      use value <- decode.field("value", decode.int)
      decode.success(wire.StatsExtensionFact(extension:, id:, label:, value:))
    }),
  )
  decode.success(wire.StatsReport(
    generated_at:,
    utc_offset_minutes:,
    year:,
    first_activity_at:,
    totals:,
    longest_streak:,
    busiest_day:,
    days:,
    hours:,
    punchcard:,
    models:,
    workspaces:,
    tools:,
    longest_sessions:,
    extension_facts:,
    // The job stores a report only once the backfill is done, and older
    // builds stored none of this field.
    progress: None,
  ))
}

fn totals_decoder() -> decode.Decoder(wire.StatsTotals) {
  use sessions <- decode.field("sessions", decode.int)
  use typed_messages <- decode.field("typed_messages", decode.int)
  use turns_completed <- decode.field("turns_completed", decode.int)
  use turns_failed <- decode.field("turns_failed", decode.int)
  use turns_interrupted <- decode.field("turns_interrupted", decode.int)
  use turns_abandoned <- decode.field("turns_abandoned", decode.int)
  use stops <- decode.field("stops", decode.int)
  use cells <- decode.field("cells", decode.int)
  use tool_calls <- decode.field("tool_calls", decode.int)
  use subagents <- decode.field("subagents", decode.int)
  use subagent_parents <- decode.field("subagent_parents", decode.int)
  use max_agent_depth <- decode.field("max_agent_depth", decode.int)
  use thought_ms <- decode.field("thought_ms", decode.int)
  use active_days <- decode.field("active_days", decode.int)
  use longest_streak_days <- decode.field("longest_streak_days", decode.int)
  use provider_calls <- decode.field("provider_calls", decode.int)
  use provider_errors <- decode.field("provider_errors", decode.int)
  use input_tokens <- decode.field("input_tokens", decode.int)
  use cached_input_tokens <- decode.field("cached_input_tokens", decode.int)
  use output_tokens <- decode.field("output_tokens", decode.int)
  use reasoning_tokens <- decode.field("reasoning_tokens", decode.int)
  decode.success(wire.StatsTotals(
    sessions:,
    typed_messages:,
    turns_completed:,
    turns_failed:,
    turns_interrupted:,
    turns_abandoned:,
    stops:,
    cells:,
    tool_calls:,
    subagents:,
    subagent_parents:,
    max_agent_depth:,
    thought_ms:,
    active_days:,
    longest_streak_days:,
    provider_calls:,
    provider_errors:,
    input_tokens:,
    cached_input_tokens:,
    output_tokens:,
    reasoning_tokens:,
  ))
}

fn day_decoder() -> decode.Decoder(wire.StatsDay) {
  use date <- decode.field("date", decode.string)
  use turns <- decode.field("turns", decode.int)
  use typed_messages <- decode.field("typed_messages", decode.int)
  decode.success(wire.StatsDay(date:, turns:, typed_messages:))
}

fn tally_decoder() -> decode.Decoder(wire.WrappedKaomojiTally) {
  use total <- decode.field("total", decode.int)
  use distinct <- decode.field("distinct", decode.int)
  use top <- decode.field(
    "top",
    decode.list({
      use kaomoji <- decode.field("kaomoji", decode.string)
      use count <- decode.field("count", decode.int)
      decode.success(wire.WrappedKaomoji(kaomoji:, count:))
    }),
  )
  decode.success(wire.WrappedKaomojiTally(total:, distinct:, top:))
}
