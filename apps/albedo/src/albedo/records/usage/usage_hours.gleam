//// What the provider calls used, read from the hourly totals that
//// `migrations/usage_hours` keeps beside the request ledger. A summary reads
//// the totals for a window of days, never the ledger, so it costs the same
//// however long the history is. A window can be narrowed to one provider's
//// rows, or to one account of it, while the scopes it saw are read before that
//// narrowing: a client that narrows still knows what it could choose.

import albedo/generated/sql/records/usage/usage_hours/daily_sql
import albedo/generated/sql/records/usage/usage_hours/model_sql
import albedo/generated/sql/records/usage/usage_hours_sql
import albedo_sdk/store
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

/// Counts as the providers reported them; one that left a count out adds
/// nothing to it. Cached input is part of `input_tokens`, as every provider's
/// reducer records it, so it is kept beside the input rather than added to it.
pub type Total {
  Total(
    calls: Int,
    errors: Int,
    input_tokens: Int,
    cached_input_tokens: Int,
    cache_creation_tokens: Int,
    output_tokens: Int,
    reasoning_tokens: Int,
  )
}

/// One day of the client's, `start_ms` being its midnight as a Unix time.
pub type Day {
  Day(start_ms: Int, total: Total)
}

/// What one profile, account and model used over the whole window. An empty
/// account is a provider without an account pool.
pub type Line {
  Line(
    profile: String,
    provider: String,
    account: String,
    model: String,
    total: Total,
  )
}

/// A provider and account that used the window, spelled as `Line` spells them:
/// an empty account is a provider without an account pool.
pub type Scope {
  Scope(provider: String, account: String)
}

/// Which rows of the window a summary counts. `scopes` is read before it is
/// applied, so it always lists the whole window.
pub type Filter {
  /// Every provider and account.
  AllScopes
  /// One provider's rows, and one account of them when `account` is `Some`.
  /// `Some("")` is that provider's own use, without an account pool.
  OfProvider(provider: String, account: Option(String))
}

pub type Summary {
  Summary(
    days: List(Day),
    lines: List(Line),
    /// Every provider and account with use in the window, before `filter`
    /// narrowed the totals.
    scopes: List(Scope),
    /// Whether `lines` or `scopes` holds less than the window matched.
    lines_truncated: Bool,
    scopes_truncated: Bool,
  )
}

const day_ms = 86_400_000

/// The lines kept, most used first.
const most_lines = 100

/// The scopes kept: enough for a selector to list every provider and account a
/// client is ever likely to have.
const most_scopes = 200

pub const empty = Total(0, 0, 0, 0, 0, 0, 0)

/// The last `days` days, the one `now_ms` falls in included, for a client whose
/// clock is `offset_ms` ahead of UTC. A day without use is an empty total.
/// Hours are UTC, so a half-hour zone puts the hour that straddles its midnight
/// in the earlier day.
///
/// `filter` narrows the days and the lines; `scopes` lists every provider and
/// account the window saw, so a client can offer a choice it is not currently
/// showing. Each list is read with room for one row more than it keeps, which
/// is what says whether it was cut short, and the days come from one aggregate
/// over every matching hour, never from the lines: a window with more models
/// than lines still totals all of them.
pub fn summary(
  ledger: store.Store,
  now_ms: Int,
  days: Int,
  offset_ms: Int,
  filter: Filter,
) -> Result(Summary, String) {
  store.snapshot(ledger, fn(db) {
    let today = { now_ms + offset_ms } / day_ms
    let first = today - days + 1
    let since = first * day_ms - offset_ms
    let until = { today + 1 } * day_ms - offset_ms
    use daily <- result.try(daily_totals(db, since, until, offset_ms, filter))
    use lines <- result.try(model_totals(db, since, until, filter))
    use scopes <- result.try(
      usage_hours_sql.scopes(db:, since:, until:, page_size: most_scopes + 1)
      |> result.map(list.map(_, fn(row) { Scope(row.provider, row.account) })),
    )
    let used = dict.from_list(daily)
    Ok(Summary(
      days: list.repeat(Nil, days)
        |> list.index_map(fn(_, offset) {
          let day = first + offset
          Day(
            start_ms: day * day_ms - offset_ms,
            total: dict.get(used, day) |> result.unwrap(empty),
          )
        }),
      lines: list.take(lines, most_lines),
      scopes: list.take(scopes, most_scopes),
      lines_truncated: list.length(lines) > most_lines,
      scopes_truncated: list.length(scopes) > most_scopes,
    ))
  })
}

fn daily_totals(
  db: sqlight.Connection,
  since: Int,
  until: Int,
  offset_ms: Int,
  filter: Filter,
) -> Result(List(#(Int, Total)), String) {
  let rows = case filter {
    AllScopes -> daily_sql.window(db:, since:, until:, offset_ms:)
    OfProvider(provider, None) ->
      daily_sql.provider_window(db:, since:, until:, offset_ms:, provider:)
    OfProvider(provider, Some(account)) ->
      daily_sql.account_window(
        db:,
        since:,
        until:,
        offset_ms:,
        provider:,
        account:,
      )
  }
  rows
  |> result.map(
    list.map(_, fn(row) {
      #(
        row.day,
        Total(
          row.calls,
          row.errors,
          row.input_tokens,
          row.cached_input_tokens,
          row.cache_creation_tokens,
          row.output_tokens,
          row.reasoning_tokens,
        ),
      )
    }),
  )
}

fn model_totals(
  db: sqlight.Connection,
  since: Int,
  until: Int,
  filter: Filter,
) -> Result(List(Line), String) {
  let page_size = most_lines + 1
  let rows = case filter {
    AllScopes -> model_sql.window(db:, since:, until:, page_size:)
    OfProvider(provider, None) ->
      model_sql.provider_window(db:, since:, until:, provider:, page_size:)
    OfProvider(provider, Some(account)) ->
      model_sql.account_window(
        db:,
        since:,
        until:,
        provider:,
        account:,
        page_size:,
      )
  }
  rows
  |> result.map(
    list.map(_, fn(row) {
      Line(
        row.profile,
        row.provider,
        row.account,
        row.model,
        Total(
          row.calls,
          row.errors,
          row.input_tokens,
          row.cached_input_tokens,
          row.cache_creation_tokens,
          row.output_tokens,
          row.reasoning_tokens,
        ),
      )
    }),
  )
}
