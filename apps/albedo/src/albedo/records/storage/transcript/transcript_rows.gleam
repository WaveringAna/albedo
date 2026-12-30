//// The reads of the `transcript` table, its `continuation_markers`, and the
//// `transcript_text` index that core injects for the SDK's history and
//// search (`core_tables.Transcript`). `albedo/records/history/conversation`,
//// `albedo/records/storage/operations`, and `albedo/records/storage/transcript/transcript_text` own
//// their schema and migrations; `sdk/history` and `sdk/search` check a
//// caller's capabilities before they call these.

import albedo/generated/sql/records/storage/transcript/transcript_rows/window_sql
import albedo/generated/sql/records/storage/transcript/transcript_rows_sql
import albedo_env/log
import albedo_model as types
import albedo_sdk/conversation_text
import albedo_sdk/core_tables.{type Hits, type Window, Hits}
import albedo_sdk/transcript.{
  type Snapshot, type SourceStats, Snapshot, SourceStats,
}
import albedo_sdk/transcript_codec.{type SourceRow} as codec
import albedo_sqlite
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

/// The operations `core_store.tables` gathers.
pub fn operations(
  conversation_page: fn(sqlight.Connection, Snapshot, Int, Int) ->
    Result(conversation_text.Page, String),
) -> core_tables.Transcript {
  core_tables.Transcript(
    snapshot:,
    source_stats:,
    latest_user_seq:,
    rows_before:,
    seqs: transcript_rows_sql.seqs,
    span:,
    image_fits:,
    sources:,
    conversation_page:,
    user_payload:,
    uploads:,
    newest:,
    bounds:,
    window:,
    candidates:,
    holding:,
    payloads:,
  )
}

/// Saves the unreadable row's bytes in `transcript_quarantine` and replaces
/// the row with a note. The caller's transaction covers both writes.
pub fn heal_in(
  db: sqlight.Connection,
  session: String,
  position: Int,
  payload: BitArray,
) -> Result(types.Input, String) {
  let body =
    "A transcript item here could not be read and was set aside (row "
    <> int.to_string(position)
    <> ")."
  let note = types.User("<system-note>" <> body <> "</system-note>")
  let healed_kind = transcript.Note("note", body)
  use _ <- result.try(transcript_rows_sql.heal_in(
    db:,
    seq: Some(position),
    session:,
    payload:,
  ))
  use _ <- result.try(transcript_rows_sql.replace_quarantined_entry(
    db:,
    payload: codec.pack(note),
    row_class: Some(transcript.row_class(note)),
    row_kind: Some(transcript.kind_json(healed_kind)),
    seq: position,
  ))
  log.warning(
    "transcript row "
    <> int.to_string(position)
    <> " of session "
    <> session
    <> " could not be read; its bytes moved to transcript_quarantine",
  )
  Ok(note)
}

/// The session's transcript and continuation append boundaries, on the
/// caller's connection.
pub fn snapshot(
  db: sqlight.Connection,
  session: String,
) -> Result(Snapshot, String) {
  use row <- result.map(
    transcript_rows_sql.snapshot(db:, session:)
    |> albedo_sqlite.first(missing: "could not capture history boundary"),
  )
  Snapshot(session, row.upper, row.continuation_upper)
}

fn source_stats(
  db: sqlight.Connection,
  snapshot: Snapshot,
  covered: Int,
) -> Result(SourceStats, String) {
  use latest <- result.try(
    transcript_rows_sql.latest_covered(
      db:,
      session: snapshot.session,
      upper: int.min(covered, snapshot.upper),
    )
    |> albedo_sqlite.first(missing: "transcript user boundary"),
  )
  use count <- result.try(
    transcript_rows_sql.covered_users(
      db:,
      session: snapshot.session,
      after: covered,
      upper: snapshot.upper,
    )
    |> albedo_sqlite.first(missing: "transcript user count"),
  )
  use uncovered <- result.try(
    transcript_rows_sql.has_uncovered(
      db:,
      session: snapshot.session,
      after: covered,
      upper: snapshot.upper,
    )
    |> albedo_sqlite.first(missing: "transcript uncovered rows"),
  )
  Ok(SourceStats(latest, uncovered == 1, count))
}

fn latest_user_seq(
  db: sqlight.Connection,
  session: String,
  upper: Int,
  nth: Int,
) -> Result(Option(Int), String) {
  transcript_rows_sql.latest_user(db:, session:, upper:, offset: nth - 1)
  |> albedo_sqlite.optional_first
}

fn rows_before(
  db: sqlight.Connection,
  session: String,
  seq: Int,
) -> Result(Option(#(Int, Int)), String) {
  transcript_rows_sql.range_before(db:, session:, before: seq)
  |> result.map(
    list.map(_, fn(row) {
      case row.first, row.last {
        Some(first), Some(last) -> Some(#(first, last))
        _, _ -> None
      }
    }),
  )
  |> result.map(fn(rows) {
    list.first(rows) |> option.from_result |> option.flatten
  })
}

fn span(
  db: sqlight.Connection,
  session: String,
  range: #(Int, Int),
) -> Result(Option(#(Int, Int)), String) {
  transcript_rows_sql.span(db:, session:, low: range.0, high: range.1)
  |> result.map(fn(rows) {
    case rows {
      [transcript_rows_sql.SpanRow(Some(first), Some(last))] ->
        Some(#(first, last))
      _ -> None
    }
  })
}

fn payload_pair(row: transcript_rows_sql.PayloadRow) -> #(Int, BitArray) {
  #(row.seq, row.payload)
}

fn image_fits(
  db: sqlight.Connection,
  session: String,
  first: Int,
  upper: Int,
) -> Result(List(#(Int, BitArray)), String) {
  transcript_rows_sql.image_fits(db:, session:, first:, upper:)
  |> result.map(list.map(_, payload_pair))
}

/// Reads a bounded page of stored transcript sources on the caller's connection.
pub fn sources(
  db: sqlight.Connection,
  session: String,
  after: Int,
  upper: Int,
  limit: Int,
) -> Result(List(SourceRow), String) {
  transcript_rows_sql.sources(db:, session:, after:, upper:, limit:)
  |> result.map(
    list.map(_, fn(row) {
      codec.stored_source(
        seq: row.seq,
        payload: row.payload,
        timestamp: row.timestamp,
        provider: row.provider,
        thought_ms: row.thought_ms,
        phase: row.phase,
        stamped: row.stamped,
      )
    }),
  )
}

fn user_payload(
  db: sqlight.Connection,
  session: String,
  seq: Int,
) -> Result(Option(BitArray), String) {
  transcript_rows_sql.user_payload(db:, session:, seq:)
  |> albedo_sqlite.optional_first
}

fn uploads(
  db: sqlight.Connection,
  session: String,
  before: Int,
  limit: Int,
) -> Result(List(Int), String) {
  case before {
    0 -> transcript_rows_sql.uploads(db:, session:, limit:)
    _ -> transcript_rows_sql.uploads_before(db:, session:, before:, limit:)
  }
}

fn newest(
  db: sqlight.Connection,
  session: String,
  limit: Int,
) -> Result(List(#(Int, BitArray)), String) {
  transcript_rows_sql.newest(db:, session:, limit:)
  |> result.map(list.map(_, payload_pair))
}

fn bounds(
  db: sqlight.Connection,
  session: String,
) -> Result(#(Int, Int), String) {
  use rows <- result.try(transcript_rows_sql.bounds(db:, session:))
  case rows {
    [row] -> Ok(#(row.low, row.high))
    _ -> Error("could not read transcript bounds")
  }
}

/// Reads one page of rows and keeps those whose payload holds the probe. The
/// page bounds the rows, so a rare probe cannot make one call scan the whole
/// transcript.
fn window(db: sqlight.Connection, window: Window) -> Result(Hits, String) {
  let read_page = case window.ascending {
    True -> window_sql.window_ascending
    False -> window_sql.window_descending
  }
  use rows <- result.try(read_page(
    db,
    window.session,
    window.low,
    window.cursor,
    window.high,
    window.rows,
    window.probe,
  ))
  case rows {
    [first, ..] ->
      case first.hit_seq {
        None -> Ok(Hits(first.last, []))
        Some(_) -> {
          let probe = literal_probe(window.probe)
          use hits <- result.map(list.try_map(rows, window_hit(_, probe)))
          Hits(first.last, option.values(hits))
        }
      }
    [] -> Error("could not read transcript search page")
  }
}

/// The query probes uncompressed payloads. It returns every compressed one, so
/// those are probed here, one decoded row at a time.
fn window_hit(
  row: window_sql.SearchWindowRow,
  probe: Option(Dynamic),
) -> Result(Option(#(Int, BitArray)), String) {
  case row.hit_seq, row.hit_payload, row.hit_raw_bytes {
    Some(seq), Some(payload), None -> Ok(Some(#(seq, payload)))
    Some(seq), Some(payload), Some(_) ->
      Ok(case codec.stored_row(payload) {
        Ok(packed) ->
          case holds(packed, probe) {
            True -> Some(#(seq, packed))
            False -> None
          }
        // The reader decides what an undecodable row counts for.
        Error(Nil) -> Some(#(seq, payload))
      })
    _, _, _ -> Error("invalid transcript search payload")
  }
}

/// A probe is an ASCII literal. When it is empty or too long for the
/// pattern compiler, let the full-text comparison decide every row.
fn literal_probe(probe: String) -> Option(Dynamic) {
  case probe {
    "" -> None
    _ -> {
      let literal =
        "\\Q" <> string.replace(probe, "\\E", "\\E\\\\E\\Q") <> "\\E"
      regex_compile(literal, [Caseless]) |> option.from_result
    }
  }
}

fn holds(payload: BitArray, probe: Option(Dynamic)) -> Bool {
  case probe {
    None -> True
    Some(pattern) ->
      regex_run(payload, pattern, [ReportErrors, Capture(None)])
      != atom.to_dynamic(atom.create("nomatch"))
  }
}

type RegexOption {
  Caseless
  ReportErrors
  Capture(captured: Option(Nil))
}

@external(erlang, "re", "compile")
fn regex_compile(
  pattern: String,
  options: List(RegexOption),
) -> Result(Dynamic, Dynamic)

@external(erlang, "re", "run")
fn regex_run(
  subject: BitArray,
  pattern: Dynamic,
  options: List(RegexOption),
) -> Dynamic

/// Up to this many candidate rows, look up their rowids directly. For denser
/// matches, scanning the smaller covering session index avoids table reads.
const sparse_candidate_rows = 4096

/// Each trigram is quoted for the index's query syntax.
pub fn index_query(trigrams: List(String)) -> String {
  list.map(trigrams, fn(trigram) {
    "\"" <> string.replace(trigram, "\"", "\"\"") <> "\""
  })
  |> string.join(" AND ")
}

fn holding(
  db: sqlight.Connection,
  session: String,
  trigrams: List(String),
  limit: Int,
) -> Result(List(Int), String) {
  transcript_rows_sql.holding(
    db:,
    query: index_query(trigrams),
    session:,
    limit:,
  )
}

fn payloads(
  db: sqlight.Connection,
  session: String,
  seqs: List(Int),
  bytes: Int,
) -> Result(List(#(Int, BitArray)), String) {
  transcript_rows_sql.search_payloads(
    db:,
    seqs: json.to_string(json.array(seqs, json.int)),
    bytes:,
  )
  |> result.map(
    list.filter_map(_, fn(row) {
      case row.session == session {
        True -> Ok(#(row.seq, row.payload))
        False -> Error(Nil)
      }
    }),
  )
}

fn candidates(
  db: sqlight.Connection,
  trigrams: List(String),
  limit: Int,
) -> Result(Option(List(String)), String) {
  let query = index_query(trigrams)
  use count <- result.try(transcript_rows_sql.candidate_count(
    db:,
    query:,
    candidate_limit: limit + 1,
  ))
  case count {
    [count] if count <= limit && count <= sparse_candidate_rows ->
      transcript_rows_sql.sparse_candidate_sessions(db:, query:)
      |> result.map(Some)
    [count] if count <= limit ->
      transcript_rows_sql.candidate_sessions(db:, query:)
      |> result.map(Some)
    _ -> Ok(None)
  }
}
