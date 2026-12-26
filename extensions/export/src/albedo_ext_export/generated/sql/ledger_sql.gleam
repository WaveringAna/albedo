import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_export/ledger/sql/findings.sql
pub type FindingRow {
  FindingRow(
    line: Int,
    ord: Int,
    path: String,
    target: String,
    category: String,
    source: String,
    start: Int,
    stop: Int,
  )
}

/// Shared return type for queries in this directory:
///   src/albedo_ext_export/ledger/sql/job.sql
///   src/albedo_ext_export/ledger/sql/session_jobs.sql
pub type JobRow {
  JobRow(
    id: String,
    session: String,
    scope: String,
    state: String,
    created_at: Int,
    updated_at: Int,
    first: Int,
    upper: Int,
    request_upper: Int,
    findings: Int,
    categories: String,
    omissions: String,
    archive_bytes: Option(Int),
    archive_sha256: Option(String),
    rules_version: Option(String),
    failure: Option(String),
    disk_needed: Option(Int),
    disk_free: Option(Int),
    revision: Int,
    lines: Int,
    progress_done: Int,
    progress_total: Int,
  )
}

fn finding_row_decoder() -> decode.Decoder(FindingRow) {
  use line <- decode.field(0, decode.int)
  use ord <- decode.field(1, decode.int)
  use path <- decode.field(2, decode.string)
  use target <- decode.field(3, decode.string)
  use category <- decode.field(4, decode.string)
  use source <- decode.field(5, decode.string)
  use start <- decode.field(6, decode.int)
  use stop <- decode.field(7, decode.int)
  decode.success(FindingRow(
    line:,
    ord:,
    path:,
    target:,
    category:,
    source:,
    start:,
    stop:,
  ))
}

fn job_row_decoder() -> decode.Decoder(JobRow) {
  use id <- decode.field(0, decode.string)
  use session <- decode.field(1, decode.string)
  use scope <- decode.field(2, decode.string)
  use state <- decode.field(3, decode.string)
  use created_at <- decode.field(4, decode.int)
  use updated_at <- decode.field(5, decode.int)
  use first <- decode.field(6, decode.int)
  use upper <- decode.field(7, decode.int)
  use request_upper <- decode.field(8, decode.int)
  use findings <- decode.field(9, decode.int)
  use categories <- decode.field(10, decode.string)
  use omissions <- decode.field(11, decode.string)
  use archive_bytes <- decode.field(12, decode.optional(decode.int))
  use archive_sha256 <- decode.field(13, decode.optional(decode.string))
  use rules_version <- decode.field(14, decode.optional(decode.string))
  use failure <- decode.field(15, decode.optional(decode.string))
  use disk_needed <- decode.field(16, decode.optional(decode.int))
  use disk_free <- decode.field(17, decode.optional(decode.int))
  use revision <- decode.field(18, decode.int)
  use lines <- decode.field(19, decode.int)
  use progress_done <- decode.field(20, decode.int)
  use progress_total <- decode.field(21, decode.int)
  decode.success(JobRow(
    id:,
    session:,
    scope:,
    state:,
    created_at:,
    updated_at:,
    first:,
    upper:,
    request_upper:,
    findings:,
    categories:,
    omissions:,
    archive_bytes:,
    archive_sha256:,
    rules_version:,
    failure:,
    disk_needed:,
    disk_free:,
    revision:,
    lines:,
    progress_done:,
    progress_total:,
  ))
}

/// Generated from src/albedo_ext_export/ledger/sql/add_finding.sql
pub fn add_finding(
  db db: sqlight.Connection,
  job job: String,
  line line: Int,
  ord ord: Int,
  path path: String,
  target target: String,
  category category: String,
  source source: String,
  start start: Int,
  stop stop: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO export_findings(job,line,ord,path,target,category,source,start,stop) VALUES(@job,@line,@ord,@path,@target,@category,@source,@start,@stop)",
    on: db,
    with: [
      sqlight.text(job),
      sqlight.int(line),
      sqlight.int(ord),
      sqlight.text(path),
      sqlight.text(target),
      sqlight.text(category),
      sqlight.text(source),
      sqlight.int(start),
      sqlight.int(stop),
    ],
  )
}

/// Generated from src/albedo_ext_export/ledger/sql/approve.sql
pub fn approve(
  db db: sqlight.Connection,
  now now: Int,
  id id: String,
  revision revision: Int,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE export_jobs SET state='ready',updated_at=@now,revision=revision+1 WHERE id=@id AND state='review' AND revision=@revision RETURNING id AS id",
    on: db,
    with: [sqlight.int(now), sqlight.text(id), sqlight.int(revision)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_export/ledger/sql/cancel.sql
pub fn cancel(
  db db: sqlight.Connection,
  now now: Int,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE export_jobs SET state='cancelled',updated_at=@now,revision=revision+1 WHERE id=@id AND state IN ('running','review','ready')",
    on: db,
    with: [sqlight.int(now), sqlight.text(id)],
  )
}

/// Generated from src/albedo_ext_export/ledger/sql/delete.sql
pub fn delete(db db: sqlight.Connection, id id: String) -> Result(Nil, String) {
  albedo_sqlite.run("DELETE FROM export_jobs WHERE id=@id", on: db, with: [
    sqlight.text(id),
  ])
}

/// Generated from src/albedo_ext_export/ledger/sql/drop_findings.sql
pub fn drop_findings(
  db db: sqlight.Connection,
  job job: String,
) -> Result(Nil, String) {
  albedo_sqlite.run("DELETE FROM export_findings WHERE job=@job", on: db, with: [
    sqlight.text(job),
  ])
}

/// Generated from src/albedo_ext_export/ledger/sql/fail.sql
pub fn fail(
  db db: sqlight.Connection,
  failure failure: String,
  disk_needed disk_needed: Option(Int),
  disk_free disk_free: Option(Int),
  now now: Int,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE export_jobs SET state='failed',failure=@failure,disk_needed=@disk_needed,disk_free=@disk_free,updated_at=@now,revision=revision+1 WHERE id=@id AND state='running'",
    on: db,
    with: [
      sqlight.text(failure),
      sqlight.nullable(sqlight.int, disk_needed),
      sqlight.nullable(sqlight.int, disk_free),
      sqlight.int(now),
      sqlight.text(id),
    ],
  )
}

/// Generated from src/albedo_ext_export/ledger/sql/findings.sql
pub fn findings(
  db db: sqlight.Connection,
  job job: String,
  line_from line_from: Int,
  after_line after_line: Int,
  after_ord after_ord: Int,
  limit limit: Int,
) -> Result(List(FindingRow), String) {
  albedo_sqlite.rows(
    "SELECT line,ord,path,target,category,source,start,stop FROM export_findings WHERE job=@job AND line>=@line_from AND (line,ord)>(@after_line,@after_ord) ORDER BY line,ord LIMIT @limit",
    on: db,
    with: [
      sqlight.text(job),
      sqlight.int(line_from),
      sqlight.int(after_line),
      sqlight.int(after_ord),
      sqlight.int(limit),
    ],
    expecting: finding_row_decoder(),
  )
}

/// Generated from src/albedo_ext_export/ledger/sql/initialise.sql
pub fn initialise(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_export/ledger/sql/initialise.sql",
      "CREATE TABLE IF NOT EXISTS export_jobs (\n id TEXT PRIMARY KEY,\n session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n scope TEXT NOT NULL CHECK(scope IN ('session','turn')),\n state TEXT NOT NULL CHECK(state IN ('running','review','ready','failed','cancelled')),\n created_at INTEGER NOT NULL,\n updated_at INTEGER NOT NULL,\n first INTEGER NOT NULL,\n upper INTEGER NOT NULL,\n request_upper INTEGER NOT NULL,\n findings INTEGER NOT NULL DEFAULT 0,\n categories TEXT NOT NULL DEFAULT '[]',\n omissions TEXT NOT NULL DEFAULT '[]',\n archive_bytes INTEGER,\n archive_sha256 TEXT,\n rules_version TEXT,\n failure TEXT,\n disk_needed INTEGER,\n disk_free INTEGER,\n revision INTEGER NOT NULL DEFAULT 1,\n lines INTEGER NOT NULL DEFAULT 0,\n progress_done INTEGER NOT NULL DEFAULT 0,\n progress_total INTEGER NOT NULL DEFAULT 0\n);\nCREATE INDEX IF NOT EXISTS export_jobs_session ON export_jobs(session,created_at);\nCREATE TABLE IF NOT EXISTS export_findings (\n job TEXT NOT NULL REFERENCES export_jobs(id) ON DELETE CASCADE,\n line INTEGER NOT NULL,\n ord INTEGER NOT NULL,\n path TEXT NOT NULL,\n target TEXT NOT NULL CHECK(target IN ('value','key')),\n category TEXT NOT NULL,\n source TEXT NOT NULL CHECK(source IN ('model','rule','keep')),\n start INTEGER NOT NULL,\n stop INTEGER NOT NULL,\n PRIMARY KEY(job,line,ord)\n) WITHOUT ROWID;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_export/ledger/sql/insert.sql
pub fn insert(
  db db: sqlight.Connection,
  id id: String,
  session session: String,
  scope scope: String,
  now now: Int,
  first first: Int,
  upper upper: Int,
  request_upper request_upper: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO export_jobs(id,session,scope,state,created_at,updated_at,first,upper,request_upper) VALUES(@id,@session,@scope,'running',@now,@now,@first,@upper,@request_upper) ON CONFLICT DO NOTHING",
    on: db,
    with: [
      sqlight.text(id),
      sqlight.text(session),
      sqlight.text(scope),
      sqlight.int(now),
      sqlight.int(first),
      sqlight.int(upper),
      sqlight.int(request_upper),
    ],
  )
}

/// Generated from src/albedo_ext_export/ledger/sql/interrupt.sql
pub fn interrupt(
  db db: sqlight.Connection,
  now now: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE export_jobs SET state='failed',failure='interrupted',updated_at=@now,revision=revision+1 WHERE state='running'",
    on: db,
    with: [sqlight.int(now)],
  )
}

/// Generated from src/albedo_ext_export/ledger/sql/job.sql
pub fn job(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(JobRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id,session,scope,state,created_at,updated_at,first,upper,request_upper,findings,categories,omissions,archive_bytes,archive_sha256,rules_version,failure,disk_needed,disk_free,revision,lines,progress_done,progress_total FROM export_jobs WHERE id=@id",
    on: db,
    with: [sqlight.text(id)],
    expecting: job_row_decoder(),
  )
}

/// Generated from src/albedo_ext_export/ledger/sql/owners.sql
pub type OwnersRow {
  OwnersRow(id: String, kept: Int)
}

/// Generated from src/albedo_ext_export/ledger/sql/owners.sql
pub fn owners(db db: sqlight.Connection) -> Result(List(OwnersRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id,CAST(state IN ('review','ready') AS INTEGER) AS kept FROM export_jobs",
    on: db,
    with: [],
    expecting: {
      use id <- decode.field(0, decode.string)
      use kept <- decode.field(1, decode.int)
      decode.success(OwnersRow(id:, kept:))
    },
  )
}

/// Generated from src/albedo_ext_export/ledger/sql/publish.sql
pub fn publish(
  db db: sqlight.Connection,
  findings findings: Int,
  categories categories: String,
  omissions omissions: String,
  archive_bytes archive_bytes: Int,
  archive_sha256 archive_sha256: String,
  rules_version rules_version: String,
  lines lines: Int,
  scanned scanned: Int,
  now now: Int,
  id id: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE export_jobs SET state='review',findings=@findings,categories=@categories,omissions=@omissions,archive_bytes=@archive_bytes,archive_sha256=@archive_sha256,rules_version=@rules_version,lines=@lines,progress_done=@scanned,progress_total=@scanned,updated_at=@now,revision=revision+1 WHERE id=@id AND state='running' RETURNING id AS id",
    on: db,
    with: [
      sqlight.int(findings),
      sqlight.text(categories),
      sqlight.text(omissions),
      sqlight.int(archive_bytes),
      sqlight.text(archive_sha256),
      sqlight.text(rules_version),
      sqlight.int(lines),
      sqlight.int(scanned),
      sqlight.int(now),
      sqlight.text(id),
    ],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_export/ledger/sql/record_progress.sql
pub fn record_progress(
  db db: sqlight.Connection,
  done done: Int,
  total total: Int,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE export_jobs SET progress_done=@done,progress_total=@total WHERE id=@id AND state IN ('failed','cancelled')",
    on: db,
    with: [sqlight.int(done), sqlight.int(total), sqlight.text(id)],
  )
}

/// Generated from src/albedo_ext_export/ledger/sql/session_jobs.sql
pub fn session_jobs(
  db db: sqlight.Connection,
  session session: String,
  limit limit: Int,
  offset offset: Int,
) -> Result(List(JobRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id,session,scope,state,created_at,updated_at,first,upper,request_upper,findings,categories,omissions,archive_bytes,archive_sha256,rules_version,failure,disk_needed,disk_free,revision,lines,progress_done,progress_total FROM export_jobs WHERE session=@session ORDER BY created_at DESC,id DESC LIMIT @limit OFFSET @offset",
    on: db,
    with: [sqlight.text(session), sqlight.int(limit), sqlight.int(offset)],
    expecting: job_row_decoder(),
  )
}
