import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/requests/sql/cache_loss.sql
///   src/albedo/records/storage/requests/sql/last_turn.sql
///   src/albedo/records/storage/requests/sql/page.sql
///   src/albedo/records/storage/requests/sql/pings.sql
pub type RequestRow {
  RequestRow(
    id: Int,
    session: String,
    seq: Option(Int),
    kind: String,
    profile: String,
    provider: String,
    account: Option(String),
    model: String,
    started_ms: Int,
    finished_ms: Int,
    outcome: String,
    status: Option(Int),
    error: Option(String),
    input_tokens: Option(Int),
    cached_input_tokens: Option(Int),
    cache_creation_tokens: Option(Int),
    cache_write_5m_tokens: Option(Int),
    cache_write_1h_tokens: Option(Int),
    output_tokens: Option(Int),
    reasoning_tokens: Option(Int),
    head_hash: String,
    inputs: Int,
    replaced: Option(Int),
    projection_hash: Option(String),
    strategy: Option(String),
    cache_marks: String,
    run_id: Option(String),
    input_chain: Option(String),
    first_event_ms: Option(Int),
    streamed_events: Option(Int),
    streamed_thinking_bytes: Option(Int),
    streamed_output_bytes: Option(Int),
    first_byte_ms: Option(Int),
    total_tokens: Option(Int),
    response_id: Option(String),
    model_version: Option(String),
    trace_id: Option(String),
    effort: Option(String),
    cost: Option(String),
    max_output_tokens: Option(Int),
    output_room: Option(Int),
  )
}

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/requests/sql/last_thread.sql
pub type ThreadRow {
  ThreadRow(
    profile: String,
    provider: String,
    account: Option(String),
    model: String,
    thread: Option(String),
    thread_inputs: Option(Int),
    thread_hash: Option(String),
  )
}

fn request_row_decoder() -> decode.Decoder(RequestRow) {
  use id <- decode.field(0, decode.int)
  use session <- decode.field(1, decode.string)
  use seq <- decode.field(2, decode.optional(decode.int))
  use kind <- decode.field(3, decode.string)
  use profile <- decode.field(4, decode.string)
  use provider <- decode.field(5, decode.string)
  use account <- decode.field(6, decode.optional(decode.string))
  use model <- decode.field(7, decode.string)
  use started_ms <- decode.field(8, decode.int)
  use finished_ms <- decode.field(9, decode.int)
  use outcome <- decode.field(10, decode.string)
  use status <- decode.field(11, decode.optional(decode.int))
  use error <- decode.field(12, decode.optional(decode.string))
  use input_tokens <- decode.field(13, decode.optional(decode.int))
  use cached_input_tokens <- decode.field(14, decode.optional(decode.int))
  use cache_creation_tokens <- decode.field(15, decode.optional(decode.int))
  use cache_write_5m_tokens <- decode.field(16, decode.optional(decode.int))
  use cache_write_1h_tokens <- decode.field(17, decode.optional(decode.int))
  use output_tokens <- decode.field(18, decode.optional(decode.int))
  use reasoning_tokens <- decode.field(19, decode.optional(decode.int))
  use head_hash <- decode.field(20, decode.string)
  use inputs <- decode.field(21, decode.int)
  use replaced <- decode.field(22, decode.optional(decode.int))
  use projection_hash <- decode.field(23, decode.optional(decode.string))
  use strategy <- decode.field(24, decode.optional(decode.string))
  use cache_marks <- decode.field(25, decode.string)
  use run_id <- decode.field(26, decode.optional(decode.string))
  use input_chain <- decode.field(27, decode.optional(decode.string))
  use first_event_ms <- decode.field(28, decode.optional(decode.int))
  use streamed_events <- decode.field(29, decode.optional(decode.int))
  use streamed_thinking_bytes <- decode.field(30, decode.optional(decode.int))
  use streamed_output_bytes <- decode.field(31, decode.optional(decode.int))
  use first_byte_ms <- decode.field(32, decode.optional(decode.int))
  use total_tokens <- decode.field(33, decode.optional(decode.int))
  use response_id <- decode.field(34, decode.optional(decode.string))
  use model_version <- decode.field(35, decode.optional(decode.string))
  use trace_id <- decode.field(36, decode.optional(decode.string))
  use effort <- decode.field(37, decode.optional(decode.string))
  use cost <- decode.field(38, decode.optional(decode.string))
  use max_output_tokens <- decode.field(39, decode.optional(decode.int))
  use output_room <- decode.field(40, decode.optional(decode.int))
  decode.success(RequestRow(
    id:,
    session:,
    seq:,
    kind:,
    profile:,
    provider:,
    account:,
    model:,
    started_ms:,
    finished_ms:,
    outcome:,
    status:,
    error:,
    input_tokens:,
    cached_input_tokens:,
    cache_creation_tokens:,
    cache_write_5m_tokens:,
    cache_write_1h_tokens:,
    output_tokens:,
    reasoning_tokens:,
    head_hash:,
    inputs:,
    replaced:,
    projection_hash:,
    strategy:,
    cache_marks:,
    run_id:,
    input_chain:,
    first_event_ms:,
    streamed_events:,
    streamed_thinking_bytes:,
    streamed_output_bytes:,
    first_byte_ms:,
    total_tokens:,
    response_id:,
    model_version:,
    trace_id:,
    effort:,
    cost:,
    max_output_tokens:,
    output_room:,
  ))
}

fn thread_row_decoder() -> decode.Decoder(ThreadRow) {
  use profile <- decode.field(0, decode.string)
  use provider <- decode.field(1, decode.string)
  use account <- decode.field(2, decode.optional(decode.string))
  use model <- decode.field(3, decode.string)
  use thread <- decode.field(4, decode.optional(decode.string))
  use thread_inputs <- decode.field(5, decode.optional(decode.int))
  use thread_hash <- decode.field(6, decode.optional(decode.string))
  decode.success(ThreadRow(
    profile:,
    provider:,
    account:,
    model:,
    thread:,
    thread_inputs:,
    thread_hash:,
  ))
}

/// Generated from src/albedo/records/storage/requests/sql/attach_request.sql
pub fn attach_request(
  db db: sqlight.Connection,
  seq seq: Option(Int),
  id id: Int,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE provider_requests SET seq = @seq WHERE id = @id AND session = @session",
    on: db,
    with: [
      sqlight.nullable(sqlight.int, seq),
      sqlight.int(id),
      sqlight.text(session),
    ],
  )
}

/// Generated from src/albedo/records/storage/requests/sql/cache_loss.sql
pub fn cache_loss(
  db db: sqlight.Connection,
  session session: String,
  id id: Int,
) -> Result(List(RequestRow), String) {
  albedo_sqlite.rows(
    "SELECT id, session, seq, kind, profile, provider, account, model, started_ms, finished_ms AS finished_ms, outcome, status, error, input_tokens, cached_input_tokens, cache_creation_tokens, cache_write_5m_tokens, cache_write_1h_tokens, output_tokens, reasoning_tokens, head_hash, inputs, replaced, projection_hash, strategy, cache_marks, run_id, input_chain, first_event_ms, streamed_events, streamed_thinking_bytes, streamed_output_bytes, first_byte_ms, total_tokens, response_id, model_version, trace_id, effort, cost, max_output_tokens, output_room FROM provider_requests WHERE session = @session AND id <= @id AND outcome = 'ok' AND kind IN ('turn', 'background') ORDER BY id DESC LIMIT 2",
    on: db,
    with: [sqlight.text(session), sqlight.int(id)],
    expecting: request_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/requests/sql/create_schema.sql
pub fn create_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/requests/sql/create_schema.sql",
      "CREATE TABLE IF NOT EXISTS provider_requests(id INTEGER PRIMARY KEY AUTOINCREMENT,session TEXT NOT NULL REFERENCES sessions(id),seq INTEGER,kind TEXT NOT NULL,profile TEXT NOT NULL,provider TEXT NOT NULL,account TEXT,model TEXT NOT NULL,started_ms INTEGER NOT NULL,finished_ms INTEGER NOT NULL,outcome TEXT NOT NULL,status INTEGER,error TEXT,input_tokens INTEGER,cached_input_tokens INTEGER,cache_creation_tokens INTEGER,cache_write_5m_tokens INTEGER,cache_write_1h_tokens INTEGER,output_tokens INTEGER,reasoning_tokens INTEGER,head_hash TEXT NOT NULL,inputs INTEGER NOT NULL,replaced INTEGER,projection_hash TEXT,strategy TEXT,cache_marks TEXT NOT NULL DEFAULT '[]',cost TEXT); CREATE INDEX IF NOT EXISTS provider_requests_session_finished ON provider_requests(session,id,finished_ms);DROP INDEX IF EXISTS provider_requests_session; CREATE INDEX IF NOT EXISTS provider_requests_head ON provider_requests(head_hash,model,id);",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/requests/sql/delete_session_provider_requests.sql
pub fn delete_session_provider_requests(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM provider_requests WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/storage/requests/sql/head_tokens.sql
pub fn head_tokens(
  db db: sqlight.Connection,
  head_hash head_hash: String,
  model model: String,
  profile profile: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(COALESCE(cached_input_tokens, 0) + cache_write_1h_tokens AS INTEGER) AS \"tokens!\" FROM provider_requests WHERE head_hash = @head_hash AND model = @model AND profile = @profile AND cache_write_1h_tokens > 0 ORDER BY id DESC LIMIT 1",
    on: db,
    with: [sqlight.text(head_hash), sqlight.text(model), sqlight.text(profile)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/requests/sql/insert_request.sql
pub fn insert_request(
  db db: sqlight.Connection,
  session session: String,
  kind kind: String,
  profile profile: String,
  provider provider: String,
  account account: Option(String),
  model model: String,
  started_ms started_ms: Int,
  finished_ms finished_ms: Int,
  outcome outcome: String,
  status status: Option(Int),
  error error: Option(String),
  input_tokens input_tokens: Option(Int),
  cached_input_tokens cached_input_tokens: Option(Int),
  cache_creation_tokens cache_creation_tokens: Option(Int),
  cache_write_5m_tokens cache_write_5m_tokens: Option(Int),
  cache_write_1h_tokens cache_write_1h_tokens: Option(Int),
  output_tokens output_tokens: Option(Int),
  reasoning_tokens reasoning_tokens: Option(Int),
  head_hash head_hash: String,
  inputs inputs: Int,
  replaced replaced: Option(Int),
  projection_hash projection_hash: Option(String),
  strategy strategy: Option(String),
  cache_marks cache_marks: String,
  run_id run_id: Option(String),
  input_chain input_chain: Option(String),
  first_event_ms first_event_ms: Option(Int),
  streamed_events streamed_events: Option(Int),
  streamed_thinking_bytes streamed_thinking_bytes: Option(Int),
  streamed_output_bytes streamed_output_bytes: Option(Int),
  first_byte_ms first_byte_ms: Option(Int),
  total_tokens total_tokens: Option(Int),
  response_id response_id: Option(String),
  model_version model_version: Option(String),
  trace_id trace_id: Option(String),
  effort effort: Option(String),
  cost cost: Option(String),
  max_output_tokens max_output_tokens: Option(Int),
  output_room output_room: Option(Int),
  thread thread: Option(String),
  thread_inputs thread_inputs: Option(Int),
  thread_hash thread_hash: Option(String),
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "INSERT INTO provider_requests ( session, seq, kind, profile, provider, account, model, started_ms, finished_ms, outcome, status, error, input_tokens, cached_input_tokens, cache_creation_tokens, cache_write_5m_tokens, cache_write_1h_tokens, output_tokens, reasoning_tokens, head_hash, inputs, replaced, projection_hash, strategy, cache_marks, run_id, input_chain, first_event_ms, streamed_events, streamed_thinking_bytes, streamed_output_bytes, first_byte_ms, total_tokens, response_id, model_version, trace_id, effort, cost, max_output_tokens, output_room, thread, thread_inputs, thread_hash ) VALUES ( @session, NULL, @kind, @profile, @provider, @account, @model, @started_ms, @finished_ms, @outcome, @status, @error, @input_tokens, @cached_input_tokens, @cache_creation_tokens, @cache_write_5m_tokens, @cache_write_1h_tokens, @output_tokens, @reasoning_tokens, @head_hash, @inputs, @replaced, @projection_hash, @strategy, @cache_marks, @run_id, @input_chain, @first_event_ms, @streamed_events, @streamed_thinking_bytes, @streamed_output_bytes, @first_byte_ms, @total_tokens, @response_id, @model_version, @trace_id, @effort, @cost, @max_output_tokens, @output_room, @thread, @thread_inputs, @thread_hash ) RETURNING id",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(kind),
      sqlight.text(profile),
      sqlight.text(provider),
      sqlight.nullable(sqlight.text, account),
      sqlight.text(model),
      sqlight.int(started_ms),
      sqlight.int(finished_ms),
      sqlight.text(outcome),
      sqlight.nullable(sqlight.int, status),
      sqlight.nullable(sqlight.text, error),
      sqlight.nullable(sqlight.int, input_tokens),
      sqlight.nullable(sqlight.int, cached_input_tokens),
      sqlight.nullable(sqlight.int, cache_creation_tokens),
      sqlight.nullable(sqlight.int, cache_write_5m_tokens),
      sqlight.nullable(sqlight.int, cache_write_1h_tokens),
      sqlight.nullable(sqlight.int, output_tokens),
      sqlight.nullable(sqlight.int, reasoning_tokens),
      sqlight.text(head_hash),
      sqlight.int(inputs),
      sqlight.nullable(sqlight.int, replaced),
      sqlight.nullable(sqlight.text, projection_hash),
      sqlight.nullable(sqlight.text, strategy),
      sqlight.text(cache_marks),
      sqlight.nullable(sqlight.text, run_id),
      sqlight.nullable(sqlight.text, input_chain),
      sqlight.nullable(sqlight.int, first_event_ms),
      sqlight.nullable(sqlight.int, streamed_events),
      sqlight.nullable(sqlight.int, streamed_thinking_bytes),
      sqlight.nullable(sqlight.int, streamed_output_bytes),
      sqlight.nullable(sqlight.int, first_byte_ms),
      sqlight.nullable(sqlight.int, total_tokens),
      sqlight.nullable(sqlight.text, response_id),
      sqlight.nullable(sqlight.text, model_version),
      sqlight.nullable(sqlight.text, trace_id),
      sqlight.nullable(sqlight.text, effort),
      sqlight.nullable(sqlight.text, cost),
      sqlight.nullable(sqlight.int, max_output_tokens),
      sqlight.nullable(sqlight.int, output_room),
      sqlight.nullable(sqlight.text, thread),
      sqlight.nullable(sqlight.int, thread_inputs),
      sqlight.nullable(sqlight.text, thread_hash),
    ],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/requests/sql/last_thread.sql
pub fn last_thread(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(ThreadRow), String) {
  albedo_sqlite.rows(
    "SELECT profile, provider, account, model, thread, thread_inputs, thread_hash FROM provider_requests WHERE session = @session AND kind = 'turn' AND outcome = 'ok' AND seq IS NOT NULL ORDER BY id DESC LIMIT 1",
    on: db,
    with: [sqlight.text(session)],
    expecting: thread_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/requests/sql/last_turn.sql
pub fn last_turn(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(RequestRow), String) {
  albedo_sqlite.rows(
    "SELECT id, session, seq, kind, profile, provider, account, model, started_ms, finished_ms AS finished_ms, outcome, status, error, input_tokens, cached_input_tokens, cache_creation_tokens, cache_write_5m_tokens, cache_write_1h_tokens, output_tokens, reasoning_tokens, head_hash, inputs, replaced, projection_hash, strategy, cache_marks, run_id, input_chain, first_event_ms, streamed_events, streamed_thinking_bytes, streamed_output_bytes, first_byte_ms, total_tokens, response_id, model_version, trace_id, effort, cost, max_output_tokens, output_room FROM provider_requests WHERE session = @session AND kind = 'turn' AND outcome = 'ok' AND seq IS NOT NULL ORDER BY id DESC LIMIT 1",
    on: db,
    with: [sqlight.text(session)],
    expecting: request_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/requests/sql/last_turn_identity.sql
pub type LastTurnIdentityRow {
  LastTurnIdentityRow(seq: Option(Int), head_hash: String, inputs: Int)
}

/// Generated from src/albedo/records/storage/requests/sql/last_turn_identity.sql
pub fn last_turn_identity(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(LastTurnIdentityRow), String) {
  albedo_sqlite.rows(
    "SELECT seq, head_hash, inputs FROM provider_requests WHERE session = @session AND kind = 'turn' AND outcome = 'ok' AND seq IS NOT NULL ORDER BY id DESC LIMIT 1",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use seq <- decode.field(0, decode.optional(decode.int))
      use head_hash <- decode.field(1, decode.string)
      use inputs <- decode.field(2, decode.int)
      decode.success(LastTurnIdentityRow(seq:, head_hash:, inputs:))
    },
  )
}

/// Generated from src/albedo/records/storage/requests/sql/linked_rows.sql
pub type LinkedRowsRow {
  LinkedRowsRow(seq: Int, produced_by: Option(Int), first_sent_by: Option(Int))
}

/// Generated from src/albedo/records/storage/requests/sql/linked_rows.sql
pub fn linked_rows(
  db db: sqlight.Connection,
  session session: String,
  seqs seqs: String,
) -> Result(List(LinkedRowsRow), String) {
  albedo_sqlite.rows(
    "WITH asked AS MATERIALIZED ( SELECT produced_by, first_sent_by FROM transcript WHERE session = @session AND seq IN (SELECT value FROM json_each(CAST(@seqs AS TEXT))) ) SELECT seq, produced_by, first_sent_by FROM transcript WHERE session = @session AND ( produced_by IN (SELECT produced_by FROM asked) OR first_sent_by IN ( SELECT first_sent_by FROM asked UNION ALL SELECT produced_by FROM asked ) ) ORDER BY seq",
    on: db,
    with: [sqlight.text(session), sqlight.text(seqs)],
    expecting: {
      use seq <- decode.field(0, decode.int)
      use produced_by <- decode.field(1, decode.optional(decode.int))
      use first_sent_by <- decode.field(2, decode.optional(decode.int))
      decode.success(LinkedRowsRow(seq:, produced_by:, first_sent_by:))
    },
  )
}

/// Generated from src/albedo/records/storage/requests/sql/metering_by_ids.sql
pub type MeteringByIdsRow {
  MeteringByIdsRow(
    id: Int,
    model: String,
    head_hash: String,
    replaced: Option(Int),
    projection_hash: Option(String),
    strategy: Option(String),
    input_tokens: Option(Int),
    output_tokens: Option(Int),
  )
}

/// Generated from src/albedo/records/storage/requests/sql/metering_by_ids.sql
pub fn metering_by_ids(
  db db: sqlight.Connection,
  session session: String,
  ids ids: String,
) -> Result(List(MeteringByIdsRow), String) {
  albedo_sqlite.rows(
    "SELECT id, model, head_hash, replaced, projection_hash, strategy, input_tokens, output_tokens FROM provider_requests WHERE session = @session AND id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)))",
    on: db,
    with: [sqlight.text(session), sqlight.text(ids)],
    expecting: {
      use id <- decode.field(0, decode.int)
      use model <- decode.field(1, decode.string)
      use head_hash <- decode.field(2, decode.string)
      use replaced <- decode.field(3, decode.optional(decode.int))
      use projection_hash <- decode.field(4, decode.optional(decode.string))
      use strategy <- decode.field(5, decode.optional(decode.string))
      use input_tokens <- decode.field(6, decode.optional(decode.int))
      use output_tokens <- decode.field(7, decode.optional(decode.int))
      decode.success(MeteringByIdsRow(
        id:,
        model:,
        head_hash:,
        replaced:,
        projection_hash:,
        strategy:,
        input_tokens:,
        output_tokens:,
      ))
    },
  )
}

/// Generated from src/albedo/records/storage/requests/sql/outputs.sql
pub type OutputsRow {
  OutputsRow(id: Int, output_tokens: Int)
}

/// Generated from src/albedo/records/storage/requests/sql/outputs.sql
pub fn outputs(
  db db: sqlight.Connection,
  session session: String,
  ids ids: String,
) -> Result(List(OutputsRow), String) {
  albedo_sqlite.rows(
    "SELECT id, output_tokens AS output_tokens FROM provider_requests WHERE session = @session AND output_tokens IS NOT NULL AND id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)))",
    on: db,
    with: [sqlight.text(session), sqlight.text(ids)],
    expecting: {
      use id <- decode.field(0, decode.int)
      use output_tokens <- decode.field(1, decode.int)
      decode.success(OutputsRow(id:, output_tokens:))
    },
  )
}

/// Generated from src/albedo/records/storage/requests/sql/page.sql
pub fn page(
  db db: sqlight.Connection,
  session session: String,
  after after: Int,
  since_ms since_ms: Int,
  limit limit: Int,
) -> Result(List(RequestRow), String) {
  albedo_sqlite.rows(
    "SELECT id, session, seq, kind, profile, provider, account, model, started_ms, finished_ms AS finished_ms, outcome, status, error, input_tokens, cached_input_tokens, cache_creation_tokens, cache_write_5m_tokens, cache_write_1h_tokens, output_tokens, reasoning_tokens, head_hash, inputs, replaced, projection_hash, strategy, cache_marks, run_id, input_chain, first_event_ms, streamed_events, streamed_thinking_bytes, streamed_output_bytes, first_byte_ms, total_tokens, response_id, model_version, trace_id, effort, cost, max_output_tokens, output_room FROM provider_requests WHERE session = @session AND id > @after AND finished_ms >= @since_ms ORDER BY id LIMIT @limit",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.int(after),
      sqlight.int(since_ms),
      sqlight.int(limit),
    ],
    expecting: request_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/requests/sql/pings.sql
pub fn pings(
  db db: sqlight.Connection,
  session session: String,
  after after: Int,
  head_hash head_hash: String,
  inputs inputs: Int,
) -> Result(List(RequestRow), String) {
  albedo_sqlite.rows(
    "SELECT id, session, seq, kind, profile, provider, account, model, started_ms, finished_ms AS finished_ms, outcome, status, error, input_tokens, cached_input_tokens, cache_creation_tokens, cache_write_5m_tokens, cache_write_1h_tokens, output_tokens, reasoning_tokens, head_hash, inputs, replaced, projection_hash, strategy, cache_marks, run_id, input_chain, first_event_ms, streamed_events, streamed_thinking_bytes, streamed_output_bytes, first_byte_ms, total_tokens, response_id, model_version, trace_id, effort, cost, max_output_tokens, output_room FROM provider_requests WHERE session = @session AND kind = 'background' AND outcome = 'ok' AND id > @after AND head_hash = @head_hash AND inputs = @inputs ORDER BY id",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.int(after),
      sqlight.text(head_hash),
      sqlight.int(inputs),
    ],
    expecting: request_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/requests/sql/session_spend.sql
pub fn session_spend(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Option(String)), String) {
  albedo_sqlite.rows(
    "SELECT usage_spent FROM sessions WHERE id = @session",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.optional(decode.string), decode.success),
  )
}

/// Generated from src/albedo/records/storage/requests/sql/set_session_spend.sql
pub fn set_session_spend(
  db db: sqlight.Connection,
  usage_spent usage_spent: Option(String),
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET usage_spent = @usage_spent WHERE id = @session",
    on: db,
    with: [sqlight.nullable(sqlight.text, usage_spent), sqlight.text(session)],
  )
}
