//// Moves saved transcript rows so tool results follow their calls. Every
//// function runs in the caller's transaction: a row and what other tables key
//// by its seq move together or not at all.

import albedo/generated/sql/records/history/conversation/move_map_sql
import albedo/generated/sql/records/history/conversation_sql
import albedo/records/history/conversation_transcript
import albedo/records/history/tool_results
import albedo_model as types
import albedo_sdk/transcript
import albedo_sdk/transcript_codec as codec
import albedo_sqlite
import gleam/bool
import gleam/dict
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import sqlight

/// Moves saved rows of `session` by (from, to) seqs, and with them the rows
/// other tables key by seq. Positions stay; only what sits at them changes.
pub fn move_in(
  db: sqlight.Connection,
  session: String,
  moves: List(#(Int, Int)),
) -> Result(Nil, String) {
  use <- bool.guard(moves == [], Ok(Nil))
  use <- with_positions(db, moves)
  use rows <- result.try(move_map_sql.rows_to_move(db:, session:))
  let by_seq =
    list.fold(rows, dict.new(), fn(by_seq, row) {
      dict.insert(by_seq, row.seq, row)
    })
  use _ <- result.try(
    list.try_each(moves, fn(move) {
      use row <- result.try(
        dict.get(by_seq, move.0)
        |> result.replace_error("transcript row to move is missing"),
      )
      conversation_sql.replace_moved_row(
        db:,
        session:,
        seq: move.1,
        payload: row.payload,
        raw_bytes: row.raw_bytes,
        timestamp: row.timestamp,
        provider: row.provider,
        thought_ms: row.thought_ms,
        row_class: row.row_class,
        turn_id: row.turn_id,
        calls_indexed: row.calls_indexed,
        summary_indexed: row.summary_indexed,
        phase: row.phase,
        stamped: row.stamped,
        row_kind: row.row_kind,
      )
    }),
  )
  let reindex = [
    move_map_sql.remap_call_positions,
    move_map_sql.remap_submission_positions,
    move_map_sql.remap_continuation_positions,
    move_map_sql.remap_request_positions,
  ]
  use _ <- result.try(list.try_each(reindex, fn(query) { query(db, session) }))
  use _ <- result.try(move_map_sql.remap_operation_positions(db:))
  // A quarantined row is keyed by its seq, so moved ones step aside first.
  use _ <- result.try(move_map_sql.park_quarantine_positions(db:, session:))
  move_map_sql.restore_quarantine_positions(db:, session:)
}

/// Stage a transcript position map until the operation succeeds or its
/// caller rolls back the transaction.
pub fn with_positions(
  db: sqlight.Connection,
  moves: List(#(Int, Int)),
  run: fn() -> Result(Nil, String),
) -> Result(Nil, String) {
  use _ <- result.try(move_map_sql.create(db:))
  use _ <- result.try(
    moves
    |> list.sized_chunk(2048)
    |> list.try_each(fn(batch) {
      move_map_sql.stage(db:, moves: encode_moves(batch))
    }),
  )
  use _ <- result.try(run())
  move_map_sql.drop(db:)
}

fn encode_moves(moves: List(#(Int, Int))) -> String {
  json.to_string(
    json.array(moves, fn(move) { json.array([move.0, move.1], json.int) }),
  )
}

/// Settles the rows since the calls that `inputs` answer, so a note saved
/// while those calls ran moves after their results. Rows that cannot be read
/// leave the transcript as it is.
pub fn settle_in(
  db: sqlight.Connection,
  session: String,
  inputs: List(types.Input),
) -> Result(List(#(Int, Int)), String) {
  let answered = tool_results.answered(inputs)
  use <- bool.guard(answered == [], Ok([]))
  let call_ids = json.to_string(json.array(answered, json.string))
  use row <- result.try(
    conversation_sql.earliest_answered_call(db:, session:, call_ids:)
    |> albedo_sqlite.first(missing: "tool call position"),
  )
  let start = row
  case start {
    None -> Ok([])
    Some(start) -> settle_since_in(db, session, start)
  }
}

fn settle_since_in(
  db: sqlight.Connection,
  session: String,
  start: Int,
) -> Result(List(#(Int, Int)), String) {
  use rows <- result.try(
    conversation_sql.settle_since_in(db: db, session: session, seq: start)
    |> result.map(
      list.map(_, fn(row) {
        let seq = row.seq
        let payload = row.payload
        let row_class = row.row_class
        #(seq, payload, row_class)
      }),
    ),
  )
  let entries =
    list.try_map(rows, fn(row) {
      let #(seq, payload, row_class) = row
      // Only provider items and tool results are read; any other row only
      // has to stay a row that is neither.
      let input = case row_class {
        Some("other") | None ->
          codec.unpack(payload, conversation_transcript.unread)
        Some(_) -> Ok(types.User(""))
      }
      use input <- result.map(input)
      transcript.Entry(
        input,
        None,
        None,
        None,
        Some(transcript.SourceRef(session, seq)),
        None,
        False,
      )
    })
  case entries {
    Error(_) -> Ok([])
    Ok(entries) -> {
      let #(_, moves) = tool_results.settle_entries(entries)
      use _ <- result.try(move_in(db, session, moves))
      Ok(moves)
    }
  }
}

/// Where the row saved at `seq` sits after `moves`.
pub fn remap_seq(moves: List(#(Int, Int)), seq: Int) -> Int {
  case list.find(moves, fn(move) { move.0 == seq }) {
    Ok(move) -> move.1
    Error(_) -> seq
  }
}

/// `entries` with their sources pointing at where `moves` put their rows.
pub fn remap_entries(
  entries: List(transcript.Entry),
  moves: List(#(Int, Int)),
) -> List(transcript.Entry) {
  list.map(entries, fn(entry) {
    case entry.source {
      Some(transcript.SourceRef(session, seq)) ->
        transcript.Entry(
          ..entry,
          source: Some(transcript.SourceRef(session, remap_seq(moves, seq))),
        )
      None -> entry
    }
  })
}
