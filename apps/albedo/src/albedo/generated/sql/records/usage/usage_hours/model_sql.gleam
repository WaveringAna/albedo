import albedo_sqlite
import gleam/dynamic/decode
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/records/usage/usage_hours/model/sql/account_window.sql
///   src/albedo/records/usage/usage_hours/model/sql/provider_window.sql
///   src/albedo/records/usage/usage_hours/model/sql/window.sql
pub type LineRow {
  LineRow(
    profile: String,
    provider: String,
    account: String,
    model: String,
    calls: Int,
    errors: Int,
    input_tokens: Int,
    cached_input_tokens: Int,
    cache_creation_tokens: Int,
    output_tokens: Int,
    reasoning_tokens: Int,
  )
}

fn line_row_decoder() -> decode.Decoder(LineRow) {
  use profile <- decode.field(0, decode.string)
  use provider <- decode.field(1, decode.string)
  use account <- decode.field(2, decode.string)
  use model <- decode.field(3, decode.string)
  use calls <- decode.field(4, decode.int)
  use errors <- decode.field(5, decode.int)
  use input_tokens <- decode.field(6, decode.int)
  use cached_input_tokens <- decode.field(7, decode.int)
  use cache_creation_tokens <- decode.field(8, decode.int)
  use output_tokens <- decode.field(9, decode.int)
  use reasoning_tokens <- decode.field(10, decode.int)
  decode.success(LineRow(
    profile:,
    provider:,
    account:,
    model:,
    calls:,
    errors:,
    input_tokens:,
    cached_input_tokens:,
    cache_creation_tokens:,
    output_tokens:,
    reasoning_tokens:,
  ))
}

/// Generated from src/albedo/records/usage/usage_hours/model/sql/account_window.sql
pub fn account_window(
  db db: sqlight.Connection,
  since since: Int,
  until until: Int,
  provider provider: String,
  account account: String,
  page_size page_size: Int,
) -> Result(List(LineRow), String) {
  albedo_sqlite.rows(
    "SELECT profile, provider, account, model, SUM(calls) AS calls, SUM(errors) AS errors, SUM(input_tokens) AS input_tokens, SUM(cached_input_tokens) AS cached_input_tokens, SUM(cache_creation_tokens) AS cache_creation_tokens, SUM(output_tokens) AS output_tokens, SUM(reasoning_tokens) AS reasoning_tokens FROM usage_hours WHERE hour_ms >= @since AND hour_ms < @until AND provider = @provider AND account = @account GROUP BY 1, 2, 3, 4 ORDER BY SUM(input_tokens + output_tokens) DESC, 1, 2, 3, 4 LIMIT @page_size",
    on: db,
    with: [
      sqlight.int(since),
      sqlight.int(until),
      sqlight.text(provider),
      sqlight.text(account),
      sqlight.int(page_size),
    ],
    expecting: line_row_decoder(),
  )
}

/// Generated from src/albedo/records/usage/usage_hours/model/sql/provider_window.sql
pub fn provider_window(
  db db: sqlight.Connection,
  since since: Int,
  until until: Int,
  provider provider: String,
  page_size page_size: Int,
) -> Result(List(LineRow), String) {
  albedo_sqlite.rows(
    "SELECT profile, provider, account, model, SUM(calls) AS calls, SUM(errors) AS errors, SUM(input_tokens) AS input_tokens, SUM(cached_input_tokens) AS cached_input_tokens, SUM(cache_creation_tokens) AS cache_creation_tokens, SUM(output_tokens) AS output_tokens, SUM(reasoning_tokens) AS reasoning_tokens FROM usage_hours WHERE hour_ms >= @since AND hour_ms < @until AND provider = @provider GROUP BY 1, 2, 3, 4 ORDER BY SUM(input_tokens + output_tokens) DESC, 1, 2, 3, 4 LIMIT @page_size",
    on: db,
    with: [
      sqlight.int(since),
      sqlight.int(until),
      sqlight.text(provider),
      sqlight.int(page_size),
    ],
    expecting: line_row_decoder(),
  )
}

/// Generated from src/albedo/records/usage/usage_hours/model/sql/window.sql
pub fn window(
  db db: sqlight.Connection,
  since since: Int,
  until until: Int,
  page_size page_size: Int,
) -> Result(List(LineRow), String) {
  albedo_sqlite.rows(
    "SELECT profile, provider, account, model, SUM(calls) AS calls, SUM(errors) AS errors, SUM(input_tokens) AS input_tokens, SUM(cached_input_tokens) AS cached_input_tokens, SUM(cache_creation_tokens) AS cache_creation_tokens, SUM(output_tokens) AS output_tokens, SUM(reasoning_tokens) AS reasoning_tokens FROM usage_hours WHERE hour_ms >= @since AND hour_ms < @until GROUP BY 1, 2, 3, 4 ORDER BY SUM(input_tokens + output_tokens) DESC, 1, 2, 3, 4 LIMIT @page_size",
    on: db,
    with: [sqlight.int(since), sqlight.int(until), sqlight.int(page_size)],
    expecting: line_row_decoder(),
  )
}
