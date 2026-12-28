//// Bounded pages of a session's saved transcript, read through a captured
//// append boundary, with what owns each row and what ran beside it.

import albedo/generated/sql/records/history/conversation/continuations_sql
import albedo/generated/sql/records/history/conversation/range_entries_sql
import albedo/generated/sql/records/history/conversation/range_sizes_sql
import albedo/generated/sql/records/history/conversation_sql
import albedo/records/commands/shell_commands
import albedo/records/history/conversation_transcript
import albedo/records/storage/mail
import albedo/records/storage/operations
import albedo/records/storage/sessions/session_prompts
import albedo_model as types
import albedo_sdk/images as image_store
import albedo_sdk/letter as mail_value
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript
import albedo_sdk/transcript_codec.{type SourceRow} as codec
import albedo_sqlite
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

pub type Direction {
  Before(position: Int)
  After(position: Int)
}

pub type Range {
  Range(
    snapshot: transcript.Snapshot,
    direction: Direction,
    limit: Int,
    continuation_after: Int,
  )
}

pub type TranscriptOwnership {
  TranscriptOwnership(
    position: Int,
    turn_id: Option(String),
    input_id: Option(String),
    display: Option(operations.Display),
    image_fit: Option(transcript.ImageFit),
    letter: Option(mail_value.Letter),
    kind: Option(transcript.Kind),
    speaker: String,
  )
}

pub type Continuation {
  Continuation(
    input_id: String,
    position: Int,
    display: operations.Display,
    timestamp: Option(Int),
    turn_id: Option(String),
    order: Int,
  )
}

/// A committed continuation remains readable after its input receipt expires.
pub fn continuation(
  ledger: store.Store,
  session: String,
  input_id: String,
) -> Result(Option(Continuation), String) {
  store.reading(ledger, fn(db) {
    use rows <- result.map(continuations_sql.continuation_by_operation(
      db:,
      session:,
      operation: input_id,
    ))
    list.first(rows)
    |> option.from_result
    |> option.map(decode_continuation)
  })
}

fn decode_continuation(row: continuations_sql.ContinuationRow) -> Continuation {
  Continuation(
    row.operation_id,
    row.seq,
    operations.decode_display(row.payload),
    row.timestamp,
    row.turn_id,
    row.marker_order,
  )
}

pub type SourcePage {
  SourcePage(
    entries: List(transcript.SourcedEntry),
    ownership: List(TranscriptOwnership),
    shell_commands: List(shell_commands.Command),
    has_more: Bool,
    has_older: Bool,
    has_newer: Bool,
    continuations: List(Continuation),
    more_continuations: Bool,
    traces: List(#(String, Dynamic)),
    tools: List(ToolAssociation),
  )
}

pub type ToolAssociation {
  ToolAssociation(
    result_position: Int,
    call_id: String,
    name: String,
    call_position: Int,
    arguments: Option(String),
    arguments_bytes: Int,
    call_index: Int,
    /// The live progress identity recorded with the result; None for rows
    /// written before it was recorded.
    progress_call_id: Option(String),
    title: Option(String),
    failed: Bool,
    started_at: Option(Int),
  )
}

fn tool_associations_in(
  db: sqlight.Connection,
  session: String,
  entries: List(transcript.SourcedEntry),
) -> Result(List(ToolAssociation), String) {
  let wanted =
    list.filter_map(entries, fn(entry) {
      case entry.entry.input {
        types.ToolOutput(call_id, _, _) -> Ok(#(entry.source.seq, call_id))
        _ -> Error(Nil)
      }
    })
  case wanted {
    [] -> Ok([])
    _ -> {
      let wanted =
        json.to_string(
          json.array(wanted, fn(pair) {
            json.preprocessed_array([json.int(pair.0), json.string(pair.1)])
          }),
        )
      use rows <- result.try(conversation_sql.tool_result_associations(
        db:,
        max_inline_bytes: 8192,
        wanted:,
        session:,
      ))
      list.try_map(rows, fn(row) {
        use arguments <- result.try(
          conversation_transcript.decode_tool_arguments(
            row.payload,
            row.call_id,
          ),
        )
        Ok(ToolAssociation(
          row.result_position,
          row.call_id,
          row.name,
          row.call_position,
          arguments,
          row.arguments_bytes,
          row.call_index,
          row.progress_call_id,
          row.tool_title,
          row.failed != 0,
          row.started_at,
        ))
      })
    }
  }
}

fn range_sizes(
  db: sqlight.Connection,
  range: Range,
  page_size: Int,
) -> Result(List(range_sizes_sql.RangeSizeRow), String) {
  let session = range.snapshot.session
  let upper = range.snapshot.upper
  case range.direction {
    Before(boundary) ->
      range_sizes_sql.before(db:, session:, upper:, boundary:, page_size:)
    After(boundary) ->
      range_sizes_sql.after(db:, session:, upper:, boundary:, page_size:)
  }
}

fn range_entries(
  db: sqlight.Connection,
  range: Range,
  page_size: Int,
  read: fn(String) -> Result(String, Nil),
) -> Result(List(#(SourceRow, TranscriptOwnership)), String) {
  let session = range.snapshot.session
  let upper = range.snapshot.upper
  use rows <- result.try(case range.direction {
    Before(boundary) ->
      range_entries_sql.before(db:, session:, upper:, boundary:, page_size:)
    After(boundary) ->
      range_entries_sql.after(db:, session:, upper:, boundary:, page_size:)
  })
  list.try_map(rows, fn(row) {
    use speaker <- result.try(history_speaker(row.speaker_metadata))
    let source =
      codec.stored_source(
        seq: row.seq,
        payload: row.payload,
        timestamp: row.timestamp,
        provider: row.provider,
        thought_ms: row.thought_ms,
        phase: row.phase,
        stamped: row.stamped,
      )
    Ok(#(
      source,
      TranscriptOwnership(
        row.seq,
        row.turn_id,
        row.input_id,
        option.map(row.display, operations.decode_display),
        codec.unpack_fit(row.payload, read) |> option.from_result,
        None,
        conversation_transcript.parse_saved_kind(row.row_kind),
        speaker,
      ),
    ))
  })
}

fn history_speaker(metadata: Option(String)) -> Result(String, String) {
  case metadata {
    None -> Ok("albedo")
    Some(raw) ->
      session_prompts.historical_name(raw)
      |> result.map(fn(name) { option.unwrap(name, "albedo") })
  }
}

/// Read a bounded chronological page through a captured append boundary.
/// Later commits cannot leak into a reset assembled from that snapshot.
pub fn read_range(
  ledger: store.Store,
  range: Range,
) -> Result(SourcePage, String) {
  let limit =
    int.min(conversation_transcript.history_page_rows, int.max(1, range.limit))
  let handle = storage.host(ledger)
  store.snapshot(ledger, fn(db) {
    let read = fn(hash) { image_store.read_in(handle, db, hash) }
    // Only integer metadata crosses the first query; large packed arguments,
    // results, and durable display bodies cannot multiply by the row limit.
    use sizes <- result.try(range_sizes(db, range, limit + 1))
    let admitted =
      conversation_transcript.history_prefix(
        list.take(sizes, limit),
        fn(row) { row.bytes },
        0,
        0,
      )
    let more_entries = list.length(sizes) > admitted
    use rows <- result.try(range_entries(db, range, admitted, read))
    use letters <- result.try(mail.history_in(
      db,
      range.snapshot.session,
      mail_input_ids(rows),
    ))
    let rows =
      list.map(rows, fn(row) {
        let letter =
          list.find(letters, fn(letter) { Some(letter.id) == row.1.input_id })
          |> option.from_result
        #(row.0, TranscriptOwnership(..row.1, letter: letter))
      })
    let selected = chronological_rows(rows, range.direction)
    use entries <- result.try(
      list.try_map(selected, fn(row) {
        codec.sourced_entry(range.snapshot.session, row.0, read)
      }),
    )
    let cell_ids = conversation_transcript.trace_cell_ids(entries)
    use traces <- result.try(conversation_transcript.traces_in(
      db,
      range.snapshot.session,
      cell_ids,
    ))
    use tools <- result.try(tool_associations_in(
      db,
      range.snapshot.session,
      entries,
    ))
    let #(lower, upper) = continuation_bounds(selected, range, more_entries)
    let session = range.snapshot.session
    let marker_after = range.continuation_after
    let marker_upper = range.snapshot.continuation_upper
    use continuation_sizes <- result.try(conversation_sql.continuation_sizes(
      db:,
      session:,
      lower:,
      upper:,
      marker_after:,
      marker_upper:,
      limit: conversation_transcript.history_page_rows + 1,
    ))
    let admitted_continuations =
      conversation_transcript.history_prefix(
        list.take(continuation_sizes, conversation_transcript.history_page_rows),
        fn(row) { row.bytes },
        0,
        0,
      )
    use continuations <- result.try(
      continuations_sql.continuation_page(
        db:,
        session:,
        lower:,
        upper:,
        marker_after:,
        marker_upper:,
        page_size: admitted_continuations,
      )
      |> result.map(list.map(_, decode_continuation)),
    )
    use directions <- result.try(page_directions(db, selected, range))
    use shell_records <- result.try(shell_commands.history_in(
      db,
      range.snapshot.session,
      list.first(entries)
        |> result.map(fn(e) { e.source.seq })
        |> result.unwrap(0),
      list.last(entries)
        |> result.map(fn(e) { e.source.seq })
        |> result.unwrap(0),
    ))
    Ok(SourcePage(
      entries,
      list.map(selected, fn(row) { row.1 }),
      shell_records,
      more_entries,
      directions.0,
      directions.1,
      list.take(continuations, conversation_transcript.history_page_rows),
      list.length(continuation_sizes) > admitted_continuations,
      traces,
      tools,
    ))
  })
}

fn chronological_rows(
  rows: List(#(SourceRow, TranscriptOwnership)),
  direction: Direction,
) -> List(#(SourceRow, TranscriptOwnership)) {
  case direction {
    Before(_) -> list.reverse(rows)
    After(_) -> rows
  }
}

fn mail_input_ids(
  rows: List(#(SourceRow, TranscriptOwnership)),
) -> List(String) {
  list.filter_map(rows, fn(row) {
    case row.1.display {
      Some(display)
        if display.source == operations.DisplayMail
        || display.source == operations.DisplayWebhook
        || display.source == operations.DisplayEvent
      -> option.to_result(row.1.input_id, Nil)
      _ -> Error(Nil)
    }
  })
}

fn continuation_bounds(
  selected: List(#(SourceRow, TranscriptOwnership)),
  range: Range,
  more_entries: Bool,
) -> #(Int, Int) {
  let lower = case selected, range.direction, more_entries {
    [first, ..], Before(_), True -> first.0.0
    [_, ..], Before(_), False -> 0
    [_, ..], After(position), _ -> int.max(0, position)
    [], After(position), _ -> int.max(0, position)
    [], Before(_), _ -> 0
  }
  let upper = case list.last(selected) {
    Ok(last) -> last.0.0
    Error(_) ->
      case range.direction {
        Before(position) -> int.min(range.snapshot.upper, position - 1)
        After(_) -> range.snapshot.upper
      }
  }
  #(lower, upper)
}

fn page_directions(
  db: sqlight.Connection,
  selected: List(#(SourceRow, TranscriptOwnership)),
  range: Range,
) -> Result(#(Bool, Bool), String) {
  case selected {
    [] -> Ok(#(False, False))
    [first, ..rest] -> {
      let last = list.last(rest) |> result.unwrap(first)
      conversation_sql.history_page_directions(
        db: db,
        session: range.snapshot.session,
        first_seq: first.0.0,
        snapshot_upper: range.snapshot.upper,
        last_seq: last.0.0,
      )
      |> result.map(
        list.map(_, fn(row) {
          let older = row.older != 0
          let newer = row.newer != 0
          #(older, newer)
        }),
      )
      |> albedo_sqlite.first(missing: "history navigation unavailable")
    }
  }
}
