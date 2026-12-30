//// The journal commits first and can outlive the tool result. Once the
//// transcript has the same output, the journal keeps its own status, value
//// and timing and reads just the output from that row. A rewrite or rewind
//// detaches the original bytes before replacing the row.

import albedo/generated/sql/kernel/cell_storage_sql as sql
import albedo/kernel as python
import albedo/kernel/cell_codec
import albedo_bytes/digest
import albedo_model as types
import albedo_sdk/transcript
import albedo_sdk/transcript_codec
import gleam/bool
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

/// Link new tool results after settlement assigns their final positions.
pub fn share_committed(
  db: sqlight.Connection,
  entries: List(transcript.Entry),
) -> Result(Nil, String) {
  list.try_each(entries, fn(entry) {
    case entry.source, entry.input {
      Some(transcript.SourceRef(session, seq)), types.ToolOutput(_, text, []) ->
        share(db, session, seq, text) |> result.replace(Nil)
      _, _ -> Ok(Nil)
    }
  })
}

/// A report may have been filtered, or the cell may have finished in the
/// background after its reply. In either case retain the journal's bytes.
pub fn share(
  db: sqlight.Connection,
  session: String,
  seq: Int,
  text: String,
) -> Result(Int, String) {
  use <- bool.guard(string.code_unit_size(text) < 512, Ok(0))
  case fields(text) {
    Ok(#(id, output)) -> {
      use <- bool.guard(string.code_unit_size(output) < 512, Ok(0))
      use rows <- result.try(sql.inline_outcome(db:, id:, session:))
      case rows {
        [bytes] -> share_matching(db, session, id, seq, output, bytes)
        _ -> Ok(0)
      }
    }
    Error(_) -> Ok(0)
  }
}

fn share_matching(
  db: sqlight.Connection,
  session: String,
  id: String,
  seq: Int,
  output: String,
  bytes: BitArray,
) -> Result(Int, String) {
  case cell_codec.unpack(bytes, fn(_) { Error(Nil) }) {
    Ok(Ok(outcome))
      if outcome.id == id && outcome.images == [] && outcome.output == output
    -> {
      let reduced = cell_codec.pack(Ok(python.Outcome(..outcome, output: "")))
      sql.share_output(
        db:,
        id:,
        session:,
        seq: Some(seq),
        payload: Some(reduced),
        hash: Some(digest.sha256(<<output:utf8>>)),
      )
      |> result.replace(1)
    }
    _ -> Ok(0)
  }
}

fn fields(text: String) -> Result(#(String, String), Nil) {
  let decoder = {
    use id <- decode.field("cell_id", decode.string)
    use output <- decode.field("output", decode.string)
    decode.success(#(id, output))
  }
  json.parse(text, decoder) |> result.replace_error(Nil)
}

/// Reject a missing or misdirected reference rather than returning empty output.
pub fn restore(
  saved: Result(python.Outcome, python.Error),
  hash: Option(BitArray),
  row: Option(BitArray),
) -> Result(Result(python.Outcome, python.Error), String) {
  case saved, hash, row {
    _, None, None -> Ok(saved)
    Ok(outcome), Some(expected), Some(bytes) if outcome.output == "" -> {
      use text <- result.try(
        stored_output(bytes) |> result.replace_error(invalid),
      )
      use #(id, output) <- result.try(
        fields(text) |> result.replace_error(invalid),
      )
      case id == outcome.id && digest.sha256(<<output:utf8>>) == expected {
        True -> Ok(Ok(python.Outcome(..outcome, output:)))
        False -> Error(invalid)
      }
    }
    _, _, _ -> Error(invalid)
  }
}

const invalid = "invalid shared cell output"

pub fn stored_output(bytes: BitArray) -> Result(String, Nil) {
  case transcript_codec.unpack(bytes, fn(_) { Error(Nil) }) {
    Ok(types.ToolOutput(_, text, [])) -> Ok(text)
    _ -> Error(Nil)
  }
}
