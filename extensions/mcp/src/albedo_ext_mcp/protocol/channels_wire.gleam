//// One Claude Code channel notification as the model reads it. A server
//// that declared `capabilities.experimental["claude/channel"]` pushes
//// `notifications/claude/channel` with `{content, meta?}`
//// (code.claude.com/docs/en/channels-reference, "Notification format"), and
//// the event reaches the model the way albedo's other external events do, a
//// header line over the content:
////
////     [mcp:server chat_id="42"]
////     content
////
//// A notification is untrusted server data: `event` bounds every part before
//// anything keeps it, and `render` keeps the header on one line. The
//// contract sets no sizes, so the limits below are albedo's, and what they
//// cut is cut silently except content, which is marked.

import albedo_bytes/scalars
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/result
import gleam/string

/// Scalars of content one event keeps, as Discord's ingest cuts a message.
pub const content_limit = 16_384

/// Meta pairs one event keeps, in key order.
pub const meta_limit = 16

/// Scalars of one meta value one event keeps.
const value_limit = 256

/// Bytes of the longest meta key one event keeps.
const key_limit = 64

/// One notification's bounded parts: its content, cut and marked at
/// `content_limit`, and its usable meta pairs in key order.
pub type Event {
  Event(content: String, meta: List(#(String, String)))
}

/// The event one `notifications/claude/channel` params value carries. Error
/// when the params carry no string `content`.
pub fn event(params: Dynamic) -> Result(Event, Nil) {
  use content <- result.try(
    decode.run(params, decode.at(["content"], decode.string))
    |> result.replace_error(Nil),
  )
  let content = case scalars.length(content) > content_limit {
    True -> scalars.take(content, content_limit) <> "\n[truncated]"
    False -> content
  }
  Ok(Event(content, meta(params)))
}

/// The header line and content the model reads for `event` from `server`.
pub fn render(server: String, event: Event) -> String {
  let attributes =
    event.meta
    |> list.map(fn(pair) { " " <> pair.0 <> "=\"" <> escape(pair.1) <> "\"" })
    |> string.concat
  "[mcp:" <> server <> attributes <> "]\n" <> event.content
}

/// A header value that stays on its line and inside its quotes.
fn escape(value: String) -> String {
  value
  |> string.replace("\\", "\\\\")
  |> string.replace("\"", "\\\"")
  |> string.replace("\n", "\\n")
  |> string.replace("\r", "\\r")
}

/// The usable meta pairs in key order: string values under identifier keys.
/// The contract drops any other entry, and so does this.
fn meta(params: Dynamic) -> List(#(String, String)) {
  decode.run(
    params,
    decode.at(["meta"], decode.dict(decode.string, decode.dynamic)),
  )
  |> result.unwrap(dict.new())
  |> dict.to_list
  |> list.filter_map(fn(field) {
    case decode.run(field.1, decode.string), identifier(field.0) {
      Ok(text), True -> Ok(#(field.0, scalars.take(text, value_limit)))
      _, _ -> Error(Nil)
    }
  })
  |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
  |> list.take(meta_limit)
}

/// Whether `name` is a meta key the contract accepts (letters, digits and
/// underscores) within `key_limit`.
fn identifier(name: String) -> Bool {
  name != ""
  && string.code_unit_size(name) <= key_limit
  && all_bytes(bit_array.from_string(name), fn(byte) {
    { byte >= 0x41 && byte <= 0x5A }
    || { byte >= 0x61 && byte <= 0x7A }
    || { byte >= 0x30 && byte <= 0x39 }
    || byte == 0x5F
  })
}

fn all_bytes(bytes: BitArray, valid: fn(Int) -> Bool) -> Bool {
  case bytes {
    <<byte, rest:bytes>> -> valid(byte) && all_bytes(rest, valid)
    _ -> True
  }
}
