//// Transcript scanning, loading, and text/trace projection helpers for
//// `albedo/records/history/conversation`.

import albedo/generated/sql/records/history/conversation/range_entries_sql
import albedo/generated/sql/records/history/conversation/range_sizes_sql
import albedo/generated/sql/records/history/conversation_sql
import albedo/kernel/journal
import albedo/records/history/tool_results
import albedo/records/storage/operations
import albedo/records/storage/transcript/transcript_rows
import albedo_model as types
import albedo_sdk/conversation_text
import albedo_sdk/image_fit
import albedo_sdk/images as image_store
import albedo_sdk/message_content as events
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript.{type FoldStep, Continue, Stop}
import albedo_sdk/transcript_codec.{type SourceRow} as codec
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import sqlight

/// Bound packed bodies before fetching them. The first row always advances
/// pagination, even when one durable entry alone exceeds the page budget.
const history_payload_bytes = 1_048_576

pub const history_page_rows = 200

/// Rows per store round trip. A transcript is read a page at a time so a
/// reader only ever holds one page of raw rows.
const load_page_rows = 128

/// Rows per page of `scan_items`.
const scan_page_rows = 64

const unanswered_call_rows = 200

/// A loaded row, and the image fit it is when it is one.
type LoadedRow =
  #(transcript.SourcedEntry, Result(transcript.ImageFit, Nil))

/// A backward read of the newest turn: its id once a row names one, the calls
/// a later result answers, the call ids already counted, and the calls found
/// open, oldest first.
type Open {
  Open(
    turn: Option(String),
    answered: set.Set(String),
    counted: set.Set(String),
    calls: List(types.ToolCall),
  )
}

/// For rows read only for their text, inside the store (which a real reader
/// would call back into).
pub fn unread(_hash: String) -> Result(String, Nil) {
  Error(Nil)
}

/// The newest message a person wrote, among rows with their kinds. Notes are
/// the daemon talking and mail comes from other agents or outside, so neither
/// names a session. A skill activation reads as the command the person typed,
/// not the prompt it submitted. A row with no kind is what a person said.
pub fn latest_user(
  rows: List(#(types.Input, Option(transcript.Kind))),
) -> Option(String) {
  list.fold(rows, None, fn(latest, row) {
    case row.0 {
      types.User(text) | types.UserImage(text, _) ->
        case option.unwrap(row.1, transcript.Said(None)) {
          transcript.Said(shown) -> Some(option.unwrap(shown, text))
          transcript.Activation(line, _) -> Some(line)
          _ -> latest
        }
      _ -> latest
    }
  })
}

/// A stored row kind; a row with none, or one this daemon did not write, has
/// none.
pub fn parse_saved_kind(text: Option(String)) -> Option(transcript.Kind) {
  option.then(text, fn(text) {
    transcript.parse_kind(text) |> option.from_result
  })
}

pub fn load_entries(
  store: store.Store,
  id: String,
) -> Result(List(transcript.Entry), String) {
  load_sources(store, id)
  |> result.map(fn(rows) { list.map(rows, fn(row) { row.entry }) })
}

/// The entries through seq `upper`, which must be the session's newest row
/// when it was committed: an error when the read ends anywhere else.
pub fn load_entries_through(
  store: store.Store,
  id: String,
  upper: Int,
) -> Result(List(transcript.Entry), String) {
  load_entries_between(store, id, -1, upper)
}

/// `load_entries_through` for the rows after seq `after` only. Image fits
/// reach back from newer rows, so these rows read as they would in the
/// whole history.
pub fn load_entries_between(
  store: store.Store,
  id: String,
  after: Int,
  upper: Int,
) -> Result(List(transcript.Entry), String) {
  use pages <- result.try(source_pages(store, id, after, upper, []))
  let newest = case pages {
    [page, ..] -> list.last(page) |> result.map(fn(row) { row.0 })
    [] -> Error(Nil)
  }
  use <- bool.guard(
    newest != Ok(upper) && !{ upper == 0 && newest == Error(Nil) },
    Error("the transcript read ended before its committed boundary"),
  )
  // Newest first, so each image fit reaches the rows before it as they are
  // decoded; prepending leaves the entries chronological.
  let read = image_store.reader(storage.host(store))
  list.try_fold(pages, #([], image_fit.replacements()), fn(acc, page) {
    list.try_fold(list.reverse(page), acc, fn(acc, row) {
      let #(entries, replacements) = acc
      use sourced <- result.map(codec.sourced_entry(id, row, read))
      let entry =
        transcript.Entry(
          ..sourced.entry,
          input: image_fit.apply_replacements(sourced.entry.input, replacements),
        )
      let replacements = case codec.unpack_fit(row.1, read) {
        Ok(fit) -> image_fit.add(replacements, fit)
        Error(_) -> replacements
      }
      #([entry, ..entries], replacements)
    })
  })
  |> result.map(fn(acc) { acc.0 })
}

/// Read durable entries with their SQLite identities in chronological order.
pub fn load_sources(
  store: store.Store,
  id: String,
) -> Result(List(transcript.SourcedEntry), String) {
  use upper <- result.try(
    store.snapshot(store, fn(db) {
      conversation_sql.load_sources(db: db, session: id)
      |> result.map(fn(rows) { list.first(rows) |> result.unwrap(-1) })
    }),
  )
  use pages <- result.try(source_pages(store, id, -1, upper, []))
  let read = image_store.reader(storage.host(store))
  pages
  |> list.reverse
  |> list.flatten
  |> list.try_map(fn(row) {
    codec.sourced_entry(id, row, read)
    |> result.map(fn(entry) { #(entry, codec.unpack_fit(row.1, read)) })
  })
  |> result.map(fitted)
}

/// The stored rows through `upper`, newest page first, each page oldest row
/// first. The reader sends them undecoded, so their payloads cross processes
/// as shared binaries and are decoded in the process that asked.
fn source_pages(
  store: store.Store,
  id: String,
  after: Int,
  upper: Int,
  pages: List(List(SourceRow)),
) -> Result(List(List(SourceRow)), String) {
  // New rows may land between pages; the captured upper bound keeps one view.
  use rows <- result.try(
    store.snapshot(store, transcript_rows.sources(
      _,
      id,
      after,
      upper,
      load_page_rows,
    )),
  )
  case list.last(rows) {
    Error(_) -> Ok(pages)
    Ok(row) ->
      case list.length(rows) == load_page_rows {
        True -> source_pages(store, id, row.0, upper, [rows, ..pages])
        False -> Ok([rows, ..pages])
      }
  }
}

/// The entries with each image fit applied to every row before it, so a
/// history read up to any row is what the model was sent at that point.
fn fitted(rows: List(LoadedRow)) -> List(transcript.SourcedEntry) {
  let #(entries, _) =
    list.fold(list.reverse(rows), #([], image_fit.replacements()), fn(acc, row) {
      let #(entries, replacements) = acc
      let #(sourced, fit) = row
      let entry = sourced.entry
      let sourced =
        transcript.SourcedEntry(
          ..sourced,
          entry: transcript.Entry(
            ..entry,
            input: image_fit.apply_replacements(entry.input, replacements),
          ),
        )
      let replacements = case fit {
        Ok(fit) -> image_fit.add(replacements, fit)
        Error(_) -> replacements
      }
      #([sourced, ..entries], replacements)
    })
  entries
}

/// The calls no tool result answers, oldest first: the ones a crash cut off.
/// A turn starts only once those are answered, so only the newest turn can
/// hold any: the read goes back from the newest row and stops at a row of an
/// older turn, rather than decoding the whole transcript.
pub fn unanswered_tool_calls(
  ledger: store.Store,
  session: String,
) -> Result(List(types.ToolCall), String) {
  open_back(
    ledger,
    session,
    9_223_372_036_854_775_807,
    Open(None, set.new(), set.new(), []),
  )
}

fn open_back(
  ledger: store.Store,
  session: String,
  before: Int,
  open: Open,
) -> Result(List(types.ToolCall), String) {
  use rows <- result.try(
    store.snapshot(ledger, conversation_sql.scan_before(
      db: _,
      session:,
      boundary: before,
      page_size: scan_page_rows,
    )),
  )
  let full = list.length(rows) == scan_page_rows
  case open_rows(rows, open), list.last(rows) {
    Continue(open), Ok(row) if full -> open_back(ledger, session, row.seq, open)
    Continue(open), _ | Stop(open), _ -> Ok(open.calls)
  }
}

fn open_rows(
  rows: List(conversation_sql.ScanRow),
  open: Open,
) -> FoldStep(Open) {
  case rows {
    [] -> Continue(open)
    [conversation_sql.ScanRow(turn_id: Some(turn), ..), ..]
      if open.turn != None && open.turn != Some(turn)
    -> Stop(open)
    [conversation_sql.ScanRow(payload:, turn_id: turn, ..), ..rest] -> {
      let open = case open.turn {
        None -> Open(..open, turn: turn)
        Some(_) -> open
      }
      case codec.unpack(payload, unread) {
        Error(_) -> open_rows(rest, open)
        Ok(input) -> open_rows(rest, open_input(open, input))
      }
    }
  }
}

/// `open` after the input before the ones read: a result answers its call,
/// and a call no later result answers is open.
fn open_input(open: Open, input: types.Input) -> Open {
  case input {
    types.ToolOutput(id, _, _) ->
      Open(..open, answered: set.insert(open.answered, id))
    types.Replay(_) ->
      list.fold(list.reverse(events.calls(input)), open, fn(open, call) {
        case
          set.contains(open.answered, call.id)
          || set.contains(open.counted, call.id)
        {
          True -> open
          False ->
            Open(..open, counted: set.insert(open.counted, call.id), calls: [
              call,
              ..open.calls
            ])
        }
      })
    _ -> open
  }
}

/// The calls run `run_id` made that none of its rows answers, oldest first.
/// Results follow their calls, so the run's newest 200 rows hold every call
/// still open. Read on the writer: a salvage reads it in its own write, after
/// the run's commits queued before it.
pub fn unanswered_calls(
  ledger: store.Store,
  session: String,
  run_id: String,
) -> Result(List(types.ToolCall), String) {
  store.query(ledger, fn(db) {
    use rows <- result.try(conversation_sql.unanswered_calls(
      db: db,
      session: session,
      turn_id: run_id,
      limit: unanswered_call_rows,
    ))
    rows
    |> list.filter_map(codec.unpack(_, unread))
    |> list.reverse
    |> tool_results.unanswered
    |> Ok
  })
}

/// The newest assistant text `run_id` wrote, or None when that turn wrote none.
pub fn last_assistant_text(
  ledger: store.Store,
  session: String,
  run_id: String,
) -> Result(Option(String), String) {
  scan_items(ledger, session, True, Some(run_id), None, fn(_, input) {
    case events.visible_assistant_text(input) {
      Some(text) -> Stop(Some(text))
      None -> Continue(None)
    }
  })
}

/// Whether a non-empty transcript holds any tool result rows.
pub fn has_tool_results(
  ledger: store.Store,
  session: String,
) -> Result(Bool, String) {
  scan_items(ledger, session, False, None, False, fn(_, input) {
    case input {
      types.ToolOutput(..) -> Stop(True)
      _ -> Continue(False)
    }
  })
}

/// Folds the session's provider items and tool results, the rows of class
/// `other`, oldest or newest first. With a `turn`, the fold stops at the first
/// row another turn wrote. Each page is decoded on its reader and only `acc`
/// comes back, so the caller never holds the transcript. Images are not read;
/// rows that do not decode are skipped.
fn scan_items(
  ledger: store.Store,
  session: String,
  newest_first: Bool,
  turn: Option(String),
  acc: a,
  step: fn(a, types.Input) -> FoldStep(a),
) -> Result(a, String) {
  let position = case newest_first {
    True -> 9_223_372_036_854_775_807
    False -> -1
  }
  scan_pages(ledger, session, newest_first, turn, position, acc, step)
}

fn scan_pages(
  ledger: store.Store,
  session: String,
  newest_first: Bool,
  turn: Option(String),
  position: Int,
  acc: a,
  step: fn(a, types.Input) -> FoldStep(a),
) -> Result(a, String) {
  let query = case newest_first {
    True -> conversation_sql.scan_before
    False -> conversation_sql.scan_after
  }
  let page =
    store.snapshot(ledger, fn(db) {
      use rows <- result.map(query(db, session, position, scan_page_rows))
      #(
        scan_rows(rows, turn, acc, step),
        list.last(rows),
        list.length(rows) == scan_page_rows,
      )
    })
  case page {
    Error(error) -> Error(error)
    Ok(#(Stop(acc), _, _)) -> Ok(acc)
    Ok(#(Continue(acc), Ok(last), True)) ->
      scan_pages(ledger, session, newest_first, turn, last.seq, acc, step)
    Ok(#(Continue(acc), _, _)) -> Ok(acc)
  }
}

fn scan_rows(
  rows: List(conversation_sql.ScanRow),
  turn: Option(String),
  acc: a,
  step: fn(a, types.Input) -> FoldStep(a),
) -> FoldStep(a) {
  case rows {
    [] -> Continue(acc)
    [conversation_sql.ScanRow(turn_id: Some(row_turn), ..), ..]
      if turn != None && turn != Some(row_turn)
    -> Stop(acc)
    [conversation_sql.ScanRow(payload:, ..), ..rest] ->
      case codec.unpack(payload, unread) {
        Error(_) -> scan_rows(rest, turn, acc, step)
        Ok(input) ->
          case step(acc, input) {
            Continue(acc) -> scan_rows(rest, turn, acc, step)
            stop -> stop
          }
      }
  }
}

pub fn decode_tool_arguments(
  payload: Option(BitArray),
  call_id: String,
) -> Result(Option(String), String) {
  case payload {
    None -> Ok(None)
    Some(payload) -> {
      use input <- result.try(
        codec.unpack(payload, unread)
        |> result.replace_error("invalid saved tool call"),
      )
      use call <- result.try(
        events.calls(input)
        |> list.find(fn(call) { call.id == call_id })
        |> result.replace_error("saved tool call association is invalid"),
      )
      Ok(Some(call.arguments))
    }
  }
}

pub fn history_prefix(
  rows: List(row),
  size: fn(row) -> Int,
  used: Int,
  count: Int,
) -> Int {
  case rows {
    [] -> count
    [row, ..rest] -> {
      let bytes = size(row)
      case count == 0 || used + bytes <= history_payload_bytes {
        True -> history_prefix(rest, size, used + bytes, count + 1)
        False -> count
      }
    }
  }
}

/// Read the visible text attributable to a human submission or assistant
/// reply. Page bounds include rows with no eligible text.
pub fn conversation_page(
  db: sqlight.Connection,
  snapshot: transcript.Snapshot,
  after: Int,
  limit: Int,
) -> Result(conversation_text.Page, String) {
  let limit = int.clamp(limit, 1, history_page_rows)
  use sizes <- result.try(range_sizes_sql.after(
    db:,
    session: snapshot.session,
    upper: snapshot.upper,
    boundary: after,
    page_size: limit + 1,
  ))
  let admitted =
    history_prefix(list.take(sizes, limit), fn(row) { row.bytes }, 0, 0)
  use rows <- result.try(range_entries_sql.after(
    db:,
    session: snapshot.session,
    upper: snapshot.upper,
    boundary: after,
    page_size: admitted,
  ))
  let through = case list.last(rows), admitted < list.length(sizes) {
    Ok(last), True -> last.seq
    _, _ -> snapshot.upper
  }
  use messages <- result.map(list.try_map(rows, conversation_message))
  conversation_text.Page(through, option.values(messages))
}

fn conversation_message(
  row: range_entries_sql.RangeEntryRow,
) -> Result(Option(conversation_text.Message), String) {
  case row.display {
    Some(saved) -> {
      let display = operations.decode_display(saved)
      let text =
        operations.human_text(
          display.operation_id,
          display.source,
          display.title_text,
        )
      Ok(
        option.map(text, conversation_text.Message(
          row.seq,
          row.timestamp,
          conversation_text.Human,
          _,
        )),
      )
    }
    None -> {
      // Text projection never consumes image bytes.
      use input <- result.map(
        codec.unpack(row.payload, fn(_) { Error(Nil) })
        |> result.replace_error("invalid saved transcript item"),
      )
      option.map(
        events.visible_assistant_text(input),
        conversation_text.Message(
          row.seq,
          row.timestamp,
          conversation_text.Assistant,
          _,
        ),
      )
    }
  }
}

pub fn trace_cell_ids(entries: List(transcript.SourcedEntry)) -> List(String) {
  list.filter_map(entries, fn(entry) {
    case entry.entry.input {
      types.ToolOutput(_, output, _) ->
        json.parse(
          output,
          decode.field("cell_id", decode.string, decode.success),
        )
        |> result.replace_error(Nil)
      _ -> Error(Nil)
    }
  })
  |> list.unique
}

/// Fork-owned observations survive deletion of the original runtime journal.
pub fn traces_in(
  db: sqlight.Connection,
  session: String,
  ids: List(String),
) -> Result(List(#(String, Dynamic)), String) {
  case ids {
    [] -> Ok([])
    _ -> {
      let cell_ids = json.to_string(json.array(ids, json.string))
      use snapshots <- result.try(conversation_sql.captured_traces(
        db:,
        session:,
        cell_ids:,
      ))
      let decoder = journal.history_trace()
      use captured <- result.try(
        list.try_map(snapshots, fn(row) {
          json.parse(row.payload, decoder)
          |> result.map(fn(value) { #(row.cell_id, value) })
          |> result.replace_error("invalid saved transcript trace")
        }),
      )
      let missing =
        list.filter(ids, fn(id) { !list.any(captured, fn(row) { row.0 == id }) })
      use live <- result.try(journal.traces_in(db, missing))
      Ok(list.append(captured, live))
    }
  }
}
