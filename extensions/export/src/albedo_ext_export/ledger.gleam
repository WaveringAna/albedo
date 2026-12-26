//// The export jobs and their findings. A job row is a derived copy's
//// receipt: the boundary it captured, where it is, and what it found. It
//// never refers to the original rows except by position, and nothing here
//// writes a core table. The rows go with their session.

import albedo_clock
import albedo_ext_export/generated/sql/ledger_sql
import albedo_sdk/storage
import albedo_sdk/trace_source
import gleam/bool
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

/// The tables the export extension creates.
pub const tables = ["export_jobs", "export_findings"]

pub type State {
  Running
  Review
  Ready
  Failed
  Cancelled
}

fn parse_state(name: String) -> State {
  case name {
    "running" -> Running
    "review" -> Review
    "ready" -> Ready
    "cancelled" -> Cancelled
    _ -> Failed
  }
}

/// Why a job failed. Each names a class of failure; none carries text from
/// the trace or from the worker.
pub type Failure {
  /// The model download broke off. What arrived is kept, so the next export
  /// continues it.
  DownloadStopped
  DownloadRefused
  DownloadDamaged
  /// The disk needs `needed` more bytes than it had, `free`.
  DiskFull(needed: Int, free: Int)
  ModelUnwritable
  RouteUnusable
  RunnerMissing
  ModelUnusable
  WorkerFailed
  WorkerTimeout
  WorkerInvalidReply
  TooLarge
  KnownSecretSurvived
  KeyCollision
  SourceUnreadable
  CredentialsUnreadable
  StorageFailed
  Interrupted
  TraceTooLarge
  Internal
}

const plain_failures = [
  DownloadStopped,
  DownloadRefused,
  DownloadDamaged,
  ModelUnwritable,
  RouteUnusable,
  RunnerMissing,
  ModelUnusable,
  WorkerFailed,
  WorkerTimeout,
  WorkerInvalidReply,
  TooLarge,
  KnownSecretSurvived,
  KeyCollision,
  SourceUnreadable,
  CredentialsUnreadable,
  StorageFailed,
  Interrupted,
  TraceTooLarge,
]

pub fn failure_code(failure: Failure) -> String {
  case failure {
    DownloadStopped -> "download_stopped"
    DownloadRefused -> "download_refused"
    DownloadDamaged -> "download_damaged"
    DiskFull(..) -> "disk_full"
    ModelUnwritable -> "model_unwritable"
    RouteUnusable -> "route_unusable"
    RunnerMissing -> "runner_missing"
    ModelUnusable -> "model_unusable"
    WorkerFailed -> "worker_failed"
    WorkerTimeout -> "worker_timeout"
    WorkerInvalidReply -> "worker_invalid_reply"
    TooLarge -> "too_large"
    KnownSecretSurvived -> "known_secret_survived"
    KeyCollision -> "key_collision"
    SourceUnreadable -> "source_unreadable"
    CredentialsUnreadable -> "credentials_unreadable"
    StorageFailed -> "storage_failed"
    Interrupted -> "interrupted"
    TraceTooLarge -> "trace_too_large"
    Internal -> "internal"
  }
}

/// The fixed sentence shown with a failure.
pub fn failure_detail(failure: Failure) -> String {
  case failure {
    DownloadStopped ->
      "the model download stopped; what arrived is kept, so trying again continues it"
    DownloadRefused -> "Hugging Face refused the model download"
    DownloadDamaged -> "the downloaded model was damaged and has been deleted"
    DiskFull(..) -> "the disk does not have room for the model"
    ModelUnwritable -> "the model folder could not be written"
    RouteUnusable -> "the outbound network settings for downloads are not valid"
    RunnerMissing -> "this albedo build does not include the model runner"
    ModelUnusable -> "the model could not be loaded"
    WorkerFailed -> "the redaction stopped unexpectedly"
    WorkerTimeout -> "the redaction stopped answering"
    WorkerInvalidReply -> "the redaction sent an invalid reply"
    TooLarge -> "a message is too long to redact"
    KnownSecretSurvived ->
      "a known credential would have remained in the redacted copy"
    KeyCollision -> "two redacted object keys would have become the same"
    SourceUnreadable -> "the session history could not be read"
    CredentialsUnreadable ->
      "the saved credentials could not be read, so they could not be removed"
    StorageFailed -> "the export files could not be written"
    Interrupted -> "albedo stopped while the export ran"
    TraceTooLarge -> "the trace passed the 2 GiB archive limit"
    Internal -> "the export stopped unexpectedly"
  }
}

fn parse_failure(row: ledger_sql.JobRow) -> Option(Failure) {
  use code <- option.map(row.failure)
  case code, row.disk_needed, row.disk_free {
    "disk_full", Some(needed), Some(free) -> DiskFull(needed:, free:)
    _, _, _ ->
      list.find(plain_failures, fn(failure) { failure_code(failure) == code })
      |> result.unwrap(Internal)
  }
}

pub fn scope_name(scope: trace_source.Scope) -> String {
  case scope {
    trace_source.WholeSession -> "session"
    trace_source.LatestTurn -> "turn"
  }
}

fn parse_scope(name: String) -> Result(trace_source.Scope, Nil) {
  case name {
    "session" -> Ok(trace_source.WholeSession)
    "turn" -> Ok(trace_source.LatestTurn)
    _ -> Error(Nil)
  }
}

pub type Job {
  Job(
    id: String,
    bounds: trace_source.Bounds,
    state: State,
    created_at: Int,
    updated_at: Int,
    findings: Int,
    categories: List(#(String, Int)),
    omissions: List(#(String, Int)),
    /// The archive's size and SHA-256, from review on.
    archive: Option(#(Int, String)),
    /// The redaction rules that ran, from review on.
    rules_version: Option(String),
    failure: Option(Failure),
    revision: Int,
    /// Rows in the redacted trace, from review on.
    lines: Int,
    /// The free text scanned of all there was, in Unicode scalars, as the
    /// scan last recorded it.
    progress: #(Int, Int),
  )
}

pub fn initialise(ledger: storage.Storage) -> Result(Nil, String) {
  storage.writing(ledger, ledger_sql.initialise(db: _))
}

fn job(row: ledger_sql.JobRow) -> Job {
  Job(
    id: row.id,
    bounds: trace_source.Bounds(
      session: row.session,
      scope: parse_scope(row.scope) |> result.unwrap(trace_source.WholeSession),
      first: row.first,
      upper: row.upper,
      request_upper: row.request_upper,
    ),
    state: parse_state(row.state),
    created_at: row.created_at,
    updated_at: row.updated_at,
    findings: row.findings,
    categories: counts(row.categories),
    omissions: counts(row.omissions),
    archive: case row.archive_bytes, row.archive_sha256 {
      Some(bytes), Some(sha256) -> Some(#(bytes, sha256))
      _, _ -> None
    },
    rules_version: row.rules_version,
    failure: parse_failure(row),
    revision: row.revision,
    lines: row.lines,
    progress: #(row.progress_done, row.progress_total),
  )
}

fn counts(text: String) -> List(#(String, Int)) {
  json.parse(
    text,
    decode.list({
      use name <- decode.field(0, decode.string)
      use count <- decode.field(1, decode.int)
      decode.success(#(name, count))
    }),
  )
  |> result.unwrap([])
}

fn encode_counts(counts: List(#(String, Int))) -> String {
  json.array(counts, fn(pair) {
    json.preprocessed_array([json.string(pair.0), json.int(pair.1)])
  })
  |> json.to_string
}

/// What an identified create found.
pub type Created {
  /// A new job, inserted running.
  Inserted(Job)
  /// A job with this id and the same intent already exists.
  Existing(Job)
  /// A job with this id exists for another session or scope.
  Conflict
}

/// Inserts a running job `id` over `bounds` unless the id exists, in one
/// transaction.
pub fn create(
  ledger: storage.Storage,
  id: String,
  bounds: trace_source.Bounds,
) -> Result(Created, String) {
  use db <- storage.writing(ledger)
  use <- storage.transaction(db)
  use found <- result.try(find(db, id))
  case found {
    Some(existing) -> Ok(same_intent(existing, bounds))
    None -> {
      use _ <- result.try(ledger_sql.insert(
        db:,
        id:,
        session: bounds.session,
        scope: scope_name(bounds.scope),
        now: albedo_clock.system_ms(),
        first: bounds.first,
        upper: bounds.upper,
        request_upper: bounds.request_upper,
      ))
      use stored <- result.try(find(db, id))
      option.to_result(stored, "export job vanished after insert")
      |> result.map(Inserted)
    }
  }
}

fn same_intent(existing: Job, bounds: trace_source.Bounds) -> Created {
  let same =
    existing.bounds.session == bounds.session
    && existing.bounds.scope == bounds.scope
  use <- bool.guard(!same, Conflict)
  Existing(existing)
}

pub fn get(ledger: storage.Storage, id: String) -> Result(Option(Job), String) {
  storage.reading(ledger, find(_, id))
}

fn find(db: sqlight.Connection, id: String) -> Result(Option(Job), String) {
  use rows <- result.map(ledger_sql.job(db:, id:))
  list.first(rows) |> option.from_result |> option.map(job)
}

/// A session's jobs, newest first: `limit` of them after skipping `offset`,
/// and whether more follow.
pub fn list(
  ledger: storage.Storage,
  session: String,
  offset: Int,
  limit: Int,
) -> Result(#(List(Job), Bool), String) {
  use rows <- result.map(
    storage.reading(ledger, ledger_sql.session_jobs(
      db: _,
      session:,
      limit: limit + 1,
      offset:,
    )),
  )
  #(list.take(rows, limit) |> list.map(job), list.length(rows) > limit)
}

/// Every job id, and whether the job still has a copy to review or download.
pub fn owners(
  ledger: storage.Storage,
) -> Result(List(#(String, Bool)), String) {
  use rows <- result.map(storage.reading(ledger, ledger_sql.owners(db: _)))
  list.map(rows, fn(row) { #(row.id, row.kept == 1) })
}

/// Fails every job an earlier daemon left running.
pub fn interrupt(ledger: storage.Storage) -> Result(Nil, String) {
  storage.writing(ledger, ledger_sql.interrupt(
    db: _,
    now: albedo_clock.system_ms(),
  ))
}

/// Records why job `id` stopped, unless it is no longer running.
pub fn fail(
  ledger: storage.Storage,
  id: String,
  failure: Failure,
) -> Result(Nil, String) {
  let #(disk_needed, disk_free) = case failure {
    DiskFull(needed:, free:) -> #(Some(needed), Some(free))
    _ -> #(None, None)
  }
  storage.writing(ledger, ledger_sql.fail(
    db: _,
    failure: failure_code(failure),
    disk_needed:,
    disk_free:,
    now: albedo_clock.system_ms(),
    id:,
  ))
}

/// Marks job `id` cancelled, unless it already failed or was cancelled.
pub fn cancel(ledger: storage.Storage, id: String) -> Result(Nil, String) {
  storage.writing(ledger, ledger_sql.cancel(
    db: _,
    now: albedo_clock.system_ms(),
    id:,
  ))
}

/// What a finished scan publishes for review.
pub type Published {
  Published(
    findings: Int,
    categories: List(#(String, Int)),
    omissions: List(#(String, Int)),
    archive_bytes: Int,
    archive_sha256: String,
    rules_version: String,
    lines: Int,
    /// The Unicode scalars of free text scanned.
    scanned: Int,
  )
}

/// Moves a running job to review with what it found; False when it is no
/// longer running, such as after a cancel or a session deletion.
pub fn publish(
  ledger: storage.Storage,
  id: String,
  published: Published,
) -> Result(Bool, String) {
  use rows <- result.map(
    storage.writing(ledger, ledger_sql.publish(
      db: _,
      findings: published.findings,
      categories: encode_counts(published.categories),
      omissions: encode_counts(published.omissions),
      archive_bytes: published.archive_bytes,
      archive_sha256: published.archive_sha256,
      rules_version: published.rules_version,
      lines: published.lines,
      scanned: published.scanned,
      now: albedo_clock.system_ms(),
      id:,
    )),
  )
  rows != []
}

/// What an approval found.
pub type Approval {
  Approved(Job)
  NotReviewable
  StaleRevision
  Missing
}

/// Moves job `id` from review to ready when its revision is `revision`.
pub fn approve(
  ledger: storage.Storage,
  id: String,
  revision: Int,
) -> Result(Approval, String) {
  use db <- storage.writing(ledger)
  use <- storage.transaction(db)
  use found <- result.try(find(db, id))
  case found {
    None -> Ok(Missing)
    Some(job) if job.revision != revision -> Ok(StaleRevision)
    Some(job) if job.state != Review -> Ok(NotReviewable)
    Some(_) -> {
      use _ <- result.try(ledger_sql.approve(
        db:,
        now: albedo_clock.system_ms(),
        id:,
        revision:,
      ))
      use stored <- result.map(find(db, id))
      option.map(stored, Approved) |> option.unwrap(Missing)
    }
  }
}

/// Records how far job `id`'s scan got, once it has stopped. The revision
/// stays: progress is not something a reviewer approves.
pub fn record_progress(
  ledger: storage.Storage,
  id: String,
  done: Int,
  total: Int,
) -> Result(Nil, String) {
  storage.writing(ledger, ledger_sql.record_progress(db: _, done:, total:, id:))
}

/// Deletes job `id` and its findings.
pub fn delete(ledger: storage.Storage, id: String) -> Result(Nil, String) {
  storage.writing(ledger, ledger_sql.delete(db: _, id:))
}

/// Deletes the findings of job `id`, for a job that will not publish.
pub fn drop_findings(
  ledger: storage.Storage,
  id: String,
) -> Result(Nil, String) {
  storage.writing(ledger, ledger_sql.drop_findings(db: _, job: id))
}

/// One redaction in the redacted trace.
pub type Finding {
  Finding(
    line: Int,
    ord: Int,
    path: String,
    /// Whether the span is in an object key rather than a string value.
    key: Bool,
    category: String,
    source: String,
    start: Int,
    end: Int,
  )
}

/// Records findings of job `id` in one transaction.
pub fn add_findings(
  ledger: storage.Storage,
  id: String,
  findings: List(Finding),
) -> Result(Nil, String) {
  use <- bool.guard(findings == [], Ok(Nil))
  use db <- storage.writing(ledger)
  use <- storage.transaction(db)
  list.try_each(findings, fn(finding) {
    ledger_sql.add_finding(
      db:,
      job: id,
      line: finding.line,
      ord: finding.ord,
      path: finding.path,
      target: target_name(finding),
      category: finding.category,
      source: finding.source,
      start: finding.start,
      stop: finding.end,
    )
  })
}

pub fn target_name(finding: Finding) -> String {
  use <- bool.guard(finding.key, "key")
  "value"
}

/// Findings of job `id` from line `line_from` on, after `after` (a line and
/// its order), in report order: at most `limit`, and whether more follow.
pub fn findings(
  ledger: storage.Storage,
  id: String,
  line_from: Int,
  after: #(Int, Int),
  limit: Int,
) -> Result(#(List(Finding), Bool), String) {
  use rows <- result.map(
    storage.reading(ledger, ledger_sql.findings(
      db: _,
      job: id,
      line_from:,
      after_line: after.0,
      after_ord: after.1,
      limit: limit + 1,
    )),
  )
  #(list.take(rows, limit) |> list.map(finding), list.length(rows) > limit)
}

fn finding(row: ledger_sql.FindingRow) -> Finding {
  Finding(
    line: row.line,
    ord: row.ord,
    path: row.path,
    key: row.target == "key",
    category: row.category,
    source: row.source,
    start: row.start,
    end: row.stop,
  )
}

pub fn finding_json(finding: Finding) -> json.Json {
  json.object([
    #("line", json.int(finding.line)),
    #("path", json.string(finding.path)),
    #("target", json.string(target_name(finding))),
    #("category", json.string(finding.category)),
    #("source", json.string(finding.source)),
    #("start", json.int(finding.start)),
    #("end", json.int(finding.end)),
  ])
}
