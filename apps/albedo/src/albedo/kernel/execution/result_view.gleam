//// How a stored python result reads in a request. Results are stored as JSON
//// for clients and reach the model as one JSON line of their status and the
//// fields that are set, then the output as printed, so code and logs arrive
//// unescaped (JSON-escaped Go source cost 28% more tokens).

import albedo/kernel/execution/tool
import albedo_clock
import albedo_model as types
import albedo_sdk/message_content
import albedo_sdk/transcript
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string

/// Tool outputs a turn has already rendered for a request. Call ids are not
/// unique on every provider, so a key also carries the output's timestamp and
/// stored size, and its outputs are told apart by their stored text.
pub opaque type Rendered {
  Rendered(views: Dict(#(String, Option(Int), Int), List(View)))
}

/// One output's request text, with what it was rendered from.
type View {
  View(stored: String, cell: Bool, text: String)
}

/// No output rendered yet.
pub fn fresh() -> Rendered {
  Rendered(dict.new())
}

/// `entries` as a request carries them, and the views to hand the next call.
/// An output whose stored text, timestamp and tool are unchanged reuses its
/// earlier text, so a tool loop parses each result once, not once a request.
pub fn request_entries(
  entries: List(transcript.Entry),
  earlier: Rendered,
) -> #(List(types.Input), Rendered) {
  let cells = cell_calls(list.map(entries, fn(entry) { entry.input }))
  let #(inputs, kept) =
    list.fold(entries, #([], dict.new()), fn(acc, entry) {
      let #(inputs, kept) = acc
      let at = transcript.model_timestamp(entry)
      case entry.input {
        types.ToolOutput(id, stored, images) -> {
          let cell = set.contains(cells, id)
          let key = #(id, at, string.code_unit_size(stored))
          let seen =
            dict.get(earlier.views, key)
            |> result.unwrap([])
            |> list.find(fn(view) { view.stored == stored && view.cell == cell })
          let view = case seen {
            Ok(view) -> view
            Error(Nil) -> View(stored, cell, output_text(stored, at, cell))
          }
          #(
            [types.ToolOutput(id, view.text, images), ..inputs],
            insert_view(kept, key, view),
          )
        }
        input -> #([transcript.stamp(input, at), ..inputs], kept)
      }
    })
  #(list.reverse(inputs), Rendered(kept))
}

fn insert_view(
  kept: Dict(#(String, Option(Int), Int), List(View)),
  key: #(String, Option(Int), Int),
  view: View,
) -> Dict(#(String, Option(Int), Int), List(View)) {
  dict.upsert(kept, key, fn(views) {
    let views = option.unwrap(views, [])
    case list.contains(views, view) {
      True -> views
      False -> [view, ..views]
    }
  })
}

/// `input` as the request carries it with its timestamp: UTC as `at` in
/// python JSON headers, or a leading `transcript.stamp` line on other user and
/// tool inputs.
pub fn request_entry(
  input: types.Input,
  at: Option(Int),
  cell_calls: Set(String),
) -> types.Input {
  case input {
    types.ToolOutput(id, stored, images) ->
      types.ToolOutput(
        id,
        output_text(stored, at, set.contains(cell_calls, id)),
        images,
      )
    _ -> transcript.stamp(input, at)
  }
}

/// A stored tool output's request text: the python view for a cell's result,
/// else the stored text under its timestamp line.
fn output_text(stored: String, at: Option(Int), cell: Bool) -> String {
  let viewed = case cell {
    True -> stored_text(stored, at)
    False -> Error(Nil)
  }
  case viewed {
    Ok(text) -> text
    Error(Nil) ->
      case transcript.stamp(types.ToolOutput("", stored, []), at) {
        types.ToolOutput(_, text, _) -> text
        _ -> stored
      }
  }
}

/// The ids of the calls to the cell tool in `inputs`.
pub fn cell_calls(inputs: List(types.Input)) -> Set(String) {
  list.flat_map(inputs, message_content.calls)
  |> list.filter(fn(call) { call.name == tool.name })
  |> list.map(fn(call) { call.id })
  |> set.from_list
}

/// A backgrounded cell doesn't count because it wakes the session itself. A
/// bare value doesn't either, it's usually only a receipt.
pub fn unread(output: types.Input) -> Bool {
  case output {
    types.ToolOutput(_, _, [_, ..]) -> True
    types.ToolOutput(_, stored, []) ->
      json.parse(stored, unread_decoder()) |> result.unwrap(True)
    _ -> False
  }
}

fn unread_decoder() -> decode.Decoder(Bool) {
  use status <- decode.field("status", decode.string)
  use output <- decode.field("output", decode.string)
  decode.success(case status {
    "backgrounded" -> False
    "ok" -> output != ""
    _ -> True
  })
}

/// The text view of a stored cell result. A call whose cell the tool could not
/// run, or whose outcome it lost, reports the cell id and why, and reaches the
/// model as saved. A call that could not run at all has an error reply, which
/// has no view.
fn stored_text(stored: String, at: Option(Int)) -> Result(String, Nil) {
  case json.parse(stored, text_decoder(at)) {
    Ok(text) -> Ok(text)
    Error(_) ->
      json.parse(stored, failure_decoder())
      |> result.replace(stored)
      |> result.replace_error(Nil)
  }
}

fn failure_decoder() -> decode.Decoder(Nil) {
  use _ <- decode.field("cell_id", decode.string)
  use _ <- decode.field("error", decode.string)
  decode.success(Nil)
}

fn text_decoder(at: Option(Int)) -> decode.Decoder(String) {
  use cell_id <- decode.field("cell_id", decode.string)
  use status <- decode.field("status", decode.string)
  use duration <- decode.field("duration", decode.optional(decode.float))
  use output <- decode.field("output", decode.string)
  use value <- decode.field("value", decode.string)
  use truncated <- decode.field("truncated", decode.bool)
  use repair <- decode.optional_field(
    "repair",
    None,
    decode.optional(decode.string),
  )
  use image_errors <- decode.optional_field(
    "image_errors",
    [],
    decode.list(decode.string),
  )
  let header =
    [
      Some(#("status", json.string(status))),
      option.map(duration, fn(seconds) { #("duration", json.float(seconds)) }),
      option.map(at, fn(milliseconds) {
        #("at", json.string(albedo_clock.utc_iso(milliseconds)))
      }),
      // output.read pages a truncated result by its id, and cells.read a
      // failure without a repair note, which would otherwise name it.
      case status, repair, truncated {
        "ok", _, False | _, Some(_), _ -> None
        _, _, _ -> Some(#("cell_id", json.string(cell_id)))
      },
      case value {
        "" -> None
        _ -> Some(#("value", json.string(value)))
      },
      case truncated {
        True -> Some(#("truncated", json.bool(True)))
        False -> None
      },
      option.map(repair, fn(note) { #("repair", json.string(note)) }),
      case image_errors {
        [] -> None
        errors -> Some(#("image_errors", json.array(errors, json.string)))
      },
    ]
    |> option.values
    |> json.object
    |> json.to_string
  decode.success(case output {
    "" -> header
    _ -> header <> "\n" <> output
  })
}
