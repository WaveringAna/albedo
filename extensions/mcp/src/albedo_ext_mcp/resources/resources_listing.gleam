//// One page of a server's resources or resource templates as a session
//// lists them (2026-07-28 server/resources, "Listing Resources" and
//// "Resource Templates"). The page is the server's own: its cursor is passed
//// back untouched, as server/utilities/pagination asks, and every field is
//// untrusted server data, bounded here before it leaves the daemon.

import albedo_bytes/scalars
import albedo_ext_mcp/client
import albedo_ext_mcp/events/events_wire
import albedo_ext_mcp/servers/endpoint
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Bytes one page's reply may take, well under the kernel's frame limit.
const reply_limit = 1_048_576

/// Bytes a reply takes beside its items and its cursor.
@internal
pub const envelope = 64

/// Which list a page is from.
pub type Listing {
  Resources
  Templates
}

/// The field naming an item, which every item kept has.
fn identifier(listing: Listing) -> String {
  case listing {
    Resources -> "uri"
    Templates -> "uriTemplate"
  }
}

/// The other fields an item keeps, and the bytes each may take. Fields the
/// spec does not name are dropped.
const described = [
  #("name", 512),
  #("title", 512),
  #("description", 2048),
  #("mimeType", 256),
]

/// Asks `server` for the page of `listing` after `cursor`, the first page
/// when there is none, and answers it as `page` shapes it.
pub fn request(
  server: endpoint.Endpoint,
  listing: Listing,
  cursor: Option(String),
) -> Result(json.Json, String) {
  use <- resourceful(server)
  let #(method, key) = case listing {
    Resources -> #("resources/list", "resources")
    Templates -> #("resources/templates/list", "resourceTemplates")
  }
  let params = case cursor {
    None -> json.object([])
    Some(cursor) -> json.object([#("cursor", json.string(cursor))])
  }
  client.request(
    server.client,
    method,
    json.to_string(params),
    server.call_timeout,
  )
  |> result.map_error(events_wire.failure_text)
  |> result.try(page(listing, key, _, reply_limit))
}

fn resourceful(
  server: endpoint.Endpoint,
  next: fn() -> Result(json.Json, String),
) -> Result(json.Json, String) {
  case
    decode.run(
      client.capabilities(server.client),
      decode.at(["resources"], decode.dict(decode.string, decode.dynamic)),
    )
  {
    Ok(_) -> next()
    Error(_) ->
      Error("MCP server " <> server.name <> " does not offer resources to list")
  }
}

/// A page as the session reads it: `resources` or `templates`, each with the
/// spec's fields the server gave, cut to their bounds; `next_cursor`, the
/// server's, None after the last page; and `truncated`, true when items were
/// left out to keep the reply within `limit` bytes. Those cannot be reached
/// by another page. A cursor is never cut, so a page whose cursor alone does
/// not fit is refused.
@internal
pub fn page(
  listing: Listing,
  key: String,
  result: Dynamic,
  limit: Int,
) -> Result(json.Json, String) {
  let decoder = {
    use items <- decode.field(key, decode.list(decode.dynamic))
    use next <- decode.optional_field(
      "nextCursor",
      None,
      decode.optional(decode.string),
    )
    decode.success(#(items, next))
  }
  use #(items, next) <- result.try(
    decode.run(result, decoder)
    |> result.replace_error("the MCP server answered without " <> key),
  )
  let field = case listing {
    Resources -> "resources"
    Templates -> "templates"
  }
  let cursor = json.nullable(next, json.string)
  let overhead = string.code_unit_size(json.to_string(cursor)) + envelope
  use <- bool.guard(
    overhead > limit,
    Error(
      "the MCP server's next cursor takes "
      <> int.to_string(overhead - envelope)
      <> " bytes, more than a page of at most "
      <> int.to_string(limit)
      <> " bytes can carry",
    ),
  )
  let #(kept, truncated) =
    list.filter_map(items, item(listing, _))
    |> fitting(limit - overhead, [])
  Ok(
    json.object([
      #(field, json.preprocessed_array(kept)),
      #("next_cursor", cursor),
      #("truncated", json.bool(truncated)),
    ]),
  )
}

/// One item's bounded fields; Error for one without its identifier.
fn item(listing: Listing, value: Dynamic) -> Result(json.Json, Nil) {
  let found =
    decode.run(value, decode.dict(decode.string, decode.dynamic))
    |> result.unwrap(dict.new())
  let text = fn(field: #(String, Int)) {
    use raw <- result.try(dict.get(found, field.0))
    use text <- result.map(
      decode.run(raw, decode.string) |> result.replace_error(Nil),
    )
    #(field.0, json.string(scalars.take_bytes(text, field.1)))
  }
  use named <- result.map(text(#(identifier(listing), 2048)))
  json.object([named, ..list.filter_map(described, text)])
}

/// The items, in order, that fit in `left` bytes, and whether any did not.
pub fn fitting(
  items: List(json.Json),
  left: Int,
  kept: List(json.Json),
) -> #(List(json.Json), Bool) {
  case items {
    [] -> #(list.reverse(kept), False)
    [next, ..rest] -> {
      let size = string.code_unit_size(json.to_string(next)) + 1
      case size > left {
        True -> #(list.reverse(kept), True)
        False -> fitting(rest, left - size, [next, ..kept])
      }
    }
  }
}
