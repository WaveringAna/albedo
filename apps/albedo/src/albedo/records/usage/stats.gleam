//// What this daemon remembers doing, for a calendar year of the client's or
//// for all time: the facts `GET /stats` and the yearly wrapped report. Counts
//// come from the hourly totals in `stats_hours` (kept by the triggers that
//// `migrations/stats_hours` installs) and `usage_hours`, and from the
//// session and family rows, so a report costs the same however long the
//// history is and never reads a transcript payload. Extensions add their own
//// counts through their stats contribution. While the backfill is still
//// counting older history, a report says how far it has got.

import albedo/generated/sql/records/usage/stats_sql
import albedo/records/storage/migrations/stats_hours
import albedo_bytes/scalars
import albedo_clock
import albedo_env/log
import albedo_sdk/extension
import albedo_sdk/store
import albedo_sqlite
import albedo_wire/usage as wire
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import sqlight

/// An extension's stats reader, with the extension's name.
pub type Source =
  #(
    String,
    fn(store.Store, extension.StatsWindow) ->
      Result(List(extension.StatsFact), String),
  )

/// An extension's tool namer, with the extension's name: see
/// `extension.ToolNamesPlugin`.
pub type Namer =
  #(
    String,
    fn(store.Store, List(String)) -> Result(List(#(String, String)), String),
  )

/// What the installed extensions add to a report.
pub type Contributions {
  Contributions(facts: List(Source), tool_names: List(Namer))
}

pub const no_contributions = Contributions([], [])

/// The times a report covers, in milliseconds since the epoch.
pub type Window {
  Window(since: Int, until: Int)
}

const day_ms = 86_400_000

/// The end of every window that has no year: the start of year 10000.
const end_of_time = 253_402_300_800_000

const most_days = 366

const most_models = 10

const most_workspaces = 10

const most_tools = 20

/// The distinct recorded tool names a report reads before it renames and
/// merges them: far more than a home calls.
const most_tool_names = 2000

const most_sessions = 5

const most_facts = 50

/// The client's calendar year `year`, for a clock `offset_minutes` ahead of
/// UTC, or all time when `year` is `None`.
pub fn window(year: Option(Int), offset_minutes: Int) -> Window {
  case year {
    None -> Window(0, end_of_time)
    Some(year) -> {
      let offset_ms = offset_minutes * 60_000
      Window(
        days_from_civil(year, 1, 1) * day_ms - offset_ms,
        days_from_civil(year + 1, 1, 1) * day_ms - offset_ms,
      )
    }
  }
}

/// The client's calendar year at `now_ms`.
pub fn current_year(now_ms: Int, offset_minutes: Int) -> Int {
  civil_from_days(floor_days(now_ms + offset_minutes * 60_000)).0
}

/// How many days of the client's `year` had a turn. While the backfill is
/// still counting older history they are read from the turns themselves.
pub fn active_days(
  ledger: store.Store,
  year: Int,
  offset_minutes: Int,
) -> Result(Int, String) {
  let Window(since, until) = window(Some(year), offset_minutes)
  let offset_ms = offset_minutes * 60_000
  store.snapshot(ledger, fn(db) {
    use gathering <- result.try(stats_hours.progress(db))
    case gathering {
      Some(_) ->
        stats_sql.turn_days(db:, offset_ms:, since:, until:)
        |> albedo_sqlite.first(missing: "turns unreadable")
      None ->
        stats_sql.days(db:, offset_ms:, since:, until:)
        |> result.map(list.count(_, fn(row) { row.turns > 0 }))
    }
  })
}

/// The report for `year`, or all time, as of `now_ms`. Hours are UTC, so a
/// half-hour zone puts the hour that straddles its midnight in the earlier
/// day. Tools are reported by the names the extensions give them, so the
/// recorded names of one tool count together. An extension whose reader
/// fails is left out and logged. While the backfill is still counting older
/// history the totals miss what it has not reached, and `progress` says how
/// far it has got.
pub fn report(
  ledger: store.Store,
  contributions: Contributions,
  now_ms: Int,
  year: Option(Int),
  offset_minutes: Int,
) -> Result(wire.StatsReport, String) {
  let Window(since, until) = window(year, offset_minutes)
  let offset_ms = offset_minutes * 60_000
  use read <- result.try(
    store.snapshot(ledger, fn(db) { read(db, since, until, offset_ms) }),
  )
  let #(days, active, streak, busiest) = activity(read.days)
  let kinds = read.kinds
  let count = fn(kind) { dict.get(kinds, #(kind, "")) |> result.unwrap(0) }
  let ended = fn(state) {
    dict.get(kinds, #("ended", state)) |> result.unwrap(0)
  }
  let tool_calls =
    dict.fold(kinds, 0, fn(sum, key, value) {
      case key {
        #("tool", _) -> sum + value
        _ -> sum
      }
    })
  Ok(wire.StatsReport(
    generated_at: albedo_clock.format_rfc3339(now_ms),
    utc_offset_minutes: offset_minutes,
    year:,
    first_activity_at: option.map(read.first_turn, albedo_clock.format_rfc3339),
    totals: wire.StatsTotals(
      sessions: count("session"),
      typed_messages: count("typed"),
      turns_completed: ended("completed"),
      turns_failed: ended("failed"),
      turns_interrupted: ended("interrupted"),
      turns_abandoned: ended("abandoned"),
      stops: count("stop"),
      cells: count("cell"),
      tool_calls:,
      subagents: read.agents.subagents,
      subagent_parents: read.agents.parents,
      max_agent_depth: read.agents.depth,
      thought_ms: count("thought"),
      active_days: active,
      longest_streak_days: case streak {
        Some(#(first, last)) -> last - first + 1
        None -> 0
      },
      provider_calls: read.provider.calls,
      provider_errors: read.provider.errors,
      input_tokens: read.provider.input_tokens,
      cached_input_tokens: read.provider.cached_input_tokens,
      output_tokens: read.provider.output_tokens,
      reasoning_tokens: read.provider.reasoning_tokens,
    ),
    longest_streak: option.map(streak, fn(streak) {
      wire.StatsStreak(start: date(streak.0), end: date(streak.1))
    }),
    busiest_day: option.map(busiest, stats_day),
    days: list.drop(days, int.max(0, list.length(days) - most_days))
      |> list.map(stats_day),
    hours: list.map(hour_range(), fn(hour) {
      list.fold(read.slots, 0, fn(sum, slot) {
        case slot.hour == hour {
          True -> sum + slot.typed
          False -> sum
        }
      })
    }),
    punchcard: list.map(int_range(7), fn(weekday) {
      list.map(hour_range(), fn(hour) {
        list.find(read.slots, fn(slot) {
          slot.weekday == weekday && slot.hour == hour
        })
        |> result.map(fn(slot) { slot.typed })
        |> result.unwrap(0)
      })
    }),
    models: list.map(read.models, fn(row) {
      wire.StatsModel(
        model: scalars.take(row.model, 256),
        calls: row.calls,
        output_tokens: row.output_tokens,
      )
    }),
    workspaces: list.map(read.workspaces, fn(row) {
      wire.StatsWorkspace(
        path: scalars.take(row.name, 4096),
        sessions: row.count,
      )
    }),
    tools: tools(ledger, contributions.tool_names, read.tools),
    longest_sessions: list.map(read.sessions, fn(row) {
      wire.StatsSession(
        id: row.id,
        title: scalars.take(row.title, 4096),
        created_at: option.map(row.created_at, albedo_clock.format_rfc3339),
        rows: row.rows,
      )
    }),
    extension_facts: facts(
      ledger,
      contributions.facts,
      extension.StatsWindow(since, until),
    ),
    progress: option.map(read.gathering, fn(gathering) {
      wire.WrappedProgress(
        phase: wire.WrappedProgressPhaseGathering,
        done: gathering.done,
        total: gathering.total,
      )
    }),
  ))
}

/// What one snapshot read.
type Read {
  Read(
    kinds: dict.Dict(#(String, String), Int),
    days: List(stats_sql.DayRow),
    slots: List(stats_sql.SlotRow),
    tools: List(stats_sql.NameRow),
    workspaces: List(stats_sql.NameRow),
    provider: stats_sql.ProviderRow,
    models: List(stats_sql.ModelRow),
    agents: stats_sql.AgentsRow,
    sessions: List(stats_sql.SessionRow),
    first_turn: Option(Int),
    gathering: Option(stats_hours.Gathering),
  )
}

fn read(
  db: sqlight.Connection,
  since: Int,
  until: Int,
  offset_ms: Int,
) -> Result(Read, String) {
  use kinds <- result.try(stats_sql.kinds(db:, since:, until:))
  use days <- result.try(stats_sql.days(db:, offset_ms:, since:, until:))
  use slots <- result.try(stats_sql.punchcard(db:, offset_ms:, since:, until:))
  use tools <- result.try(stats_sql.tools(
    db:,
    since:,
    until:,
    page_size: most_tool_names,
  ))
  use workspaces <- result.try(stats_sql.workspaces(
    db:,
    since:,
    until:,
    page_size: most_workspaces,
  ))
  use provider <- result.try(
    stats_sql.provider_totals(db:, since:, until:)
    |> albedo_sqlite.first(missing: "usage totals unreadable"),
  )
  use models <- result.try(stats_sql.models(
    db:,
    since:,
    until:,
    page_size: most_models,
  ))
  use agents <- result.try(
    stats_sql.agents(db:, since:, until:)
    |> albedo_sqlite.first(missing: "agent totals unreadable"),
  )
  use sessions <- result.try(stats_sql.longest_sessions(
    db:,
    since:,
    until:,
    page_size: most_sessions,
  ))
  use first_turn <- result.try(
    stats_sql.first_turn(db:)
    |> albedo_sqlite.first(missing: "turns unreadable"),
  )
  use gathering <- result.try(stats_hours.progress(db))
  Ok(Read(
    kinds: list.map(kinds, fn(row) { #(#(row.kind, row.name), row.count) })
      |> dict.from_list,
    days:,
    slots:,
    tools:,
    workspaces:,
    provider:,
    models:,
    agents:,
    sessions:,
    first_turn:,
    gathering:,
  ))
}

/// One day with activity: its number since the epoch in the client's clock.
type Day {
  Day(day: Int, turns: Int, typed: Int)
}

/// The days with activity, oldest first; how many had a turn; the longest
/// run of consecutive days with a turn, the latest of equal ones; and the
/// day with the most turns, the earliest of equal ones.
fn activity(
  rows: List(stats_sql.DayRow),
) -> #(List(Day), Int, Option(#(Int, Int)), Option(Day)) {
  let days =
    list.filter_map(rows, fn(row) {
      case row.turns > 0 || row.typed > 0 {
        True -> Ok(Day(row.day, row.turns, row.typed))
        False -> Error(Nil)
      }
    })
  let active = list.filter(days, fn(day) { day.turns > 0 })
  let streak =
    list.fold(active, #(None, None), fn(state, day) {
      let #(best, current) = state
      let current = case current {
        Some(#(first, last)) if last + 1 == day.day -> #(first, day.day)
        _ -> #(day.day, day.day)
      }
      let best = case best {
        Some(#(first, last)) if last - first > current.1 - current.0 ->
          Some(#(first, last))
        _ -> Some(current)
      }
      #(best, Some(current))
    }).0
  let busiest =
    list.fold(active, None, fn(best: Option(Day), day) {
      case best {
        Some(best) if best.turns >= day.turns -> Some(best)
        _ -> Some(day)
      }
    })
  #(days, list.length(active), streak, busiest)
}

fn stats_day(day: Day) -> wire.StatsDay {
  wire.StatsDay(
    date: date(day.day),
    turns: day.turns,
    typed_messages: day.typed,
  )
}

/// The most called tools, by the names the namers give them: the counts of
/// recorded names a namer gives one name are added together.
fn tools(
  ledger: store.Store,
  namers: List(Namer),
  rows: List(stats_sql.NameRow),
) -> List(wire.StatsTool) {
  let recorded = list.map(rows, fn(row) { row.name })
  let names =
    list.flat_map(namers, fn(namer) {
      let #(extension, names) = namer
      case names(ledger, recorded) {
        Ok(pairs) -> pairs
        Error(reason) -> {
          log.warning(
            "tool names from extension " <> extension <> " failed: " <> reason,
          )
          []
        }
      }
    })
    |> dict.from_list
  list.fold(rows, dict.new(), fn(calls, row) {
    let name = dict.get(names, row.name) |> result.unwrap(row.name)
    dict.upsert(calls, name, fn(count) { option.unwrap(count, 0) + row.count })
  })
  |> dict.to_list
  |> list.sort(fn(a, b) {
    int.compare(b.1, a.1) |> order.break_tie(string.compare(a.0, b.0))
  })
  |> list.take(most_tools)
  |> list.map(fn(entry) {
    wire.StatsTool(name: scalars.take(entry.0, 256), calls: entry.1)
  })
}

/// Each source's facts for `window`, in registry order, at most
/// `most_facts` in all.
fn facts(
  ledger: store.Store,
  sources: List(Source),
  window: extension.StatsWindow,
) -> List(wire.StatsExtensionFact) {
  list.flat_map(sources, fn(source) {
    let #(name, read) = source
    case read(ledger, window) {
      Ok(facts) ->
        list.map(facts, fn(fact) {
          wire.StatsExtensionFact(
            extension: scalars.take(name, 128),
            id: scalars.take(fact.id, 128),
            label: scalars.take(fact.label, 256),
            value: int.max(fact.value, 0),
          )
        })
      Error(reason) -> {
        log.warning("stats from extension " <> name <> " failed: " <> reason)
        []
      }
    }
  })
  |> list.take(most_facts)
}

/// `YYYY-MM-DD` for a day number since the epoch.
pub fn date(day: Int) -> String {
  let #(year, month, day) = civil_from_days(day)
  string.pad_start(int.to_string(year), 4, "0")
  <> "-"
  <> string.pad_start(int.to_string(month), 2, "0")
  <> "-"
  <> string.pad_start(int.to_string(day), 2, "0")
}

fn floor_days(ms: Int) -> Int {
  case int.floor_divide(ms, day_ms) {
    Ok(days) -> days
    Error(Nil) -> 0
  }
}

/// Days since 1970-01-01 of a proleptic Gregorian date.
pub fn days_from_civil(year: Int, month: Int, day: Int) -> Int {
  let year = case month <= 2 {
    True -> year - 1
    False -> year
  }
  let era = floor(year, 400)
  let year_of_era = year - era * 400
  let shifted = case month > 2 {
    True -> month - 3
    False -> month + 9
  }
  let day_of_year = { 153 * shifted + 2 } / 5 + day - 1
  let day_of_era =
    year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year
  era * 146_097 + day_of_era - 719_468
}

/// The proleptic Gregorian date of a day number since 1970-01-01.
pub fn civil_from_days(days: Int) -> #(Int, Int, Int) {
  let shifted_days = days + 719_468
  let era = floor(shifted_days, 146_097)
  let day_of_era = shifted_days - era * 146_097
  let year_of_era =
    {
      day_of_era
      - day_of_era
      / 1460
      + day_of_era
      / 36_524
      - day_of_era
      / 146_096
    }
    / 365
  let day_of_year =
    day_of_era - { 365 * year_of_era + year_of_era / 4 - year_of_era / 100 }
  let shifted = { 5 * day_of_year + 2 } / 153
  let day = day_of_year - { 153 * shifted + 2 } / 5 + 1
  let month = case shifted < 10 {
    True -> shifted + 3
    False -> shifted - 9
  }
  let year = year_of_era + era * 400
  case month <= 2 {
    True -> #(year + 1, month, day)
    False -> #(year, month, day)
  }
}

fn floor(value: Int, by: Int) -> Int {
  int.floor_divide(value, by) |> result.unwrap(0)
}

fn int_range(count: Int) -> List(Int) {
  list.repeat(Nil, count) |> list.index_map(fn(_, index) { index })
}

fn hour_range() -> List(Int) {
  int_range(24)
}
