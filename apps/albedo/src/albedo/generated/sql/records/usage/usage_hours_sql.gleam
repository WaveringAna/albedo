import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo/records/usage/usage_hours/sql/create_usage_hours.sql
pub fn create_usage_hours(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/usage/usage_hours/sql/create_usage_hours.sql",
      "CREATE TABLE IF NOT EXISTS usage_hours(hour_ms INTEGER NOT NULL,profile TEXT NOT NULL,provider TEXT NOT NULL,account TEXT NOT NULL,model TEXT NOT NULL,kind TEXT NOT NULL,calls INTEGER NOT NULL,errors INTEGER NOT NULL,input_tokens INTEGER NOT NULL,cached_input_tokens INTEGER NOT NULL,cache_creation_tokens INTEGER NOT NULL,output_tokens INTEGER NOT NULL,reasoning_tokens INTEGER NOT NULL,PRIMARY KEY(hour_ms,profile,provider,account,model,kind)) WITHOUT ROWID;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/usage/usage_hours/sql/scopes.sql
pub type ScopesRow {
  ScopesRow(provider: String, account: String)
}

/// Generated from src/albedo/records/usage/usage_hours/sql/scopes.sql
pub fn scopes(
  db db: sqlight.Connection,
  since since: Int,
  until until: Int,
  page_size page_size: Int,
) -> Result(List(ScopesRow), String) {
  albedo_sqlite.rows(
    "SELECT DISTINCT provider, account FROM usage_hours WHERE hour_ms >= @since AND hour_ms < @until ORDER BY 1,2 LIMIT @page_size",
    on: db,
    with: [sqlight.int(since), sqlight.int(until), sqlight.int(page_size)],
    expecting: {
      use provider <- decode.field(0, decode.string)
      use account <- decode.field(1, decode.string)
      decode.success(ScopesRow(provider:, account:))
    },
  )
}
