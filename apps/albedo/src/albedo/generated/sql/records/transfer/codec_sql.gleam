/// Generated from src/albedo/records/transfer/codec/sql/cell_bytes.sql
pub fn cell_bytes(column column: String) -> String {
  "CASE typeof("
  <> column
  <> ") WHEN 'null' THEN 1 WHEN 'integer' THEN 9 WHEN 'real' THEN 9 ELSE 5 + octet_length("
  <> column
  <> ") END"
}

/// Generated from src/albedo/records/transfer/codec/sql/copy_scope.sql
pub fn copy_scope(sessions sessions: String) -> String {
  "WITH transfer_scope(id) AS ("
  <> sessions
  <> "), transfer_workspace(path) AS (VALUES (?)), transfer_images(hash) AS (SELECT value FROM json_each(?))"
}

/// Generated from src/albedo/records/transfer/codec/sql/disabled_cell.sql
pub const disabled_cell = "'integer',0"

/// Generated from src/albedo/records/transfer/codec/sql/disabled_cell_bytes.sql
pub const disabled_cell_bytes = "9"

/// Generated from src/albedo/records/transfer/codec/sql/empty_scope.sql
pub const empty_scope = "SELECT NULL WHERE 0"

/// Generated from src/albedo/records/transfer/codec/sql/equal_cell.sql
pub fn equal_cell(column column: String) -> String {
  column <> "=?"
}

/// Generated from src/albedo/records/transfer/codec/sql/export_rows.sql
pub fn export_rows(
  scope scope: String,
  projection projection: String,
  table table: String,
  filter filter: String,
) -> String {
  scope
  <> " SELECT "
  <> projection
  <> " FROM "
  <> table
  <> " WHERE ("
  <> filter
  <> ")"
}

/// Generated from src/albedo/records/transfer/codec/sql/insert_missing_row.sql
pub fn insert_missing_row(
  table table: String,
  columns columns: String,
  bindings bindings: String,
) -> String {
  "INSERT OR IGNORE INTO "
  <> table
  <> " ("
  <> columns
  <> ") VALUES ("
  <> bindings
  <> ")"
}

/// Generated from src/albedo/records/transfer/codec/sql/insert_row.sql
pub fn insert_row(
  table table: String,
  columns columns: String,
  bindings bindings: String,
) -> String {
  "INSERT INTO " <> table <> " (" <> columns <> ") VALUES (" <> bindings <> ")"
}

/// Generated from src/albedo/records/transfer/codec/sql/no_reference.sql
pub const no_reference = "NULL"

/// Generated from src/albedo/records/transfer/codec/sql/oversized_row.sql
pub fn oversized_row(
  scope scope: String,
  table table: String,
  filter filter: String,
  sizes sizes: String,
  limit limit: String,
) -> String {
  scope
  <> " SELECT 1 FROM "
  <> table
  <> " WHERE ("
  <> filter
  <> ") AND ("
  <> sizes
  <> ") > "
  <> limit
  <> " LIMIT 1"
}

/// Generated from src/albedo/records/transfer/codec/sql/probe_row.sql
pub fn probe_row(table table: String, condition condition: String) -> String {
  "SELECT 1 FROM " <> table <> " WHERE " <> condition <> " LIMIT 1"
}

/// Generated from src/albedo/records/transfer/codec/sql/redacted_cell.sql
pub const redacted_cell = "'text','albedo-creds:'||lower(hex(randomblob(32)))"

/// Generated from src/albedo/records/transfer/codec/sql/redacted_cell_bytes.sql
pub const redacted_cell_bytes = "82"

/// Generated from src/albedo/records/transfer/codec/sql/session_scope.sql
pub fn session_scope(bindings bindings: String) -> String {
  "VALUES " <> bindings
}

/// Generated from src/albedo/records/transfer/codec/sql/typed_cell.sql
pub fn typed_cell(column column: String) -> String {
  "typeof(" <> column <> ")," <> column
}
