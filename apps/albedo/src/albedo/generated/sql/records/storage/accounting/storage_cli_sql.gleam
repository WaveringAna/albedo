import albedo_sqlite
import albedo_sqlite/marmot_script
import sqlight

/// Generated from src/albedo/records/storage/accounting/storage_cli/sql/enable_query_only.sql
pub fn enable_query_only(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/accounting/storage_cli/sql/enable_query_only.sql",
      "PRAGMA query_only=ON",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/accounting/storage_cli/sql/probe_shared_lock.sql
pub fn probe_shared_lock(
  db db: sqlight.Connection,
) -> Result(Nil, sqlight.Error) {
  albedo_sqlite.exec_native(
    marmot_script.source(
      "src/albedo/records/storage/accounting/storage_cli/sql/probe_shared_lock.sql",
      "PRAGMA busy_timeout=0;\nBEGIN;\nSELECT name FROM sqlite_master;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/accounting/storage_cli/sql/vacuum.sql
pub fn vacuum(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/accounting/storage_cli/sql/vacuum.sql",
      "VACUUM",
    ),
    on: db,
  )
}
