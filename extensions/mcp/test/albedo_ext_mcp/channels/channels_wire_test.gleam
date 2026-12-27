//// The Claude Code channel contract's notification mapping: what one
//// `notifications/claude/channel` params value delivers, and how each part is
//// bounded before it is kept.

import albedo_bytes/scalars
import albedo_ext_mcp/protocol/channels_wire.{Event}
import albedo_property
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string
import gleeunit/should
import qcheck

fn dynamic_of(text: String) -> Dynamic {
  case json.parse(text, decode.dynamic) {
    Ok(value) -> value
    Error(_) -> panic as "invalid test JSON"
  }
}

/// Params carrying `content` and, when there is one, `meta` as text pairs.
fn params(content: String, meta: List(#(String, String))) -> Dynamic {
  json.object([
    #("content", json.string(content)),
    #(
      "meta",
      json.object(list.map(meta, fn(pair) { #(pair.0, json.string(pair.1)) })),
    ),
  ])
  |> json.to_string
  |> dynamic_of
}

/// 1 to 20, for a meta with more pairs than a header keeps.
fn integer_range(from: Int, to: Int) -> List(Int) {
  case from > to {
    True -> []
    False -> [from, ..integer_range(from + 1, to)]
  }
}

/// What the model reads for one notification's params from `server`.
fn rendered(server: String, params: Dynamic) -> Result(String, Nil) {
  channels_wire.event(params) |> result.map(channels_wire.render(server, _))
}

fn body(result: Result(String, Nil)) -> String {
  case result {
    Ok(body) -> body
    Error(Nil) -> panic as "the notification was refused"
  }
}

pub fn a_channel_notification_names_its_server_and_meta_test() -> Nil {
  rendered(
    "fake",
    params("hello from the server", [
      #("ts", "42"),
      #("chat_id", "C1"),
    ]),
  )
  |> should.equal(Ok(
    "[mcp:fake chat_id=\"C1\" ts=\"42\"]\nhello from the server",
  ))
}

pub fn a_body_is_the_header_a_newline_and_the_content_test() -> Nil {
  channels_wire.render("fake", Event("build failed", []))
  |> should.equal("[mcp:fake]\nbuild failed")
  rendered("fake", params("build failed", []))
  |> should.equal(Ok("[mcp:fake]\nbuild failed"))
}

pub fn only_identifier_keys_are_kept_test() -> Nil {
  rendered(
    "fake",
    params("x", [
      #("chat_id", "1"),
      #("bad-key", "2"),
      #("", "3"),
      #("with.dot", "4"),
      #("日本語", "5"),
      #("under_score", "6"),
      #("digits123", "7"),
    ]),
  )
  |> should.equal(Ok(
    "[mcp:fake chat_id=\"1\" digits123=\"7\" under_score=\"6\"]\nx",
  ))
}

pub fn a_meta_value_that_is_not_text_is_dropped_test() -> Nil {
  let params =
    json.object([
      #("content", json.string("x")),
      #(
        "meta",
        json.object([#("count", json.int(3)), #("name", json.string("hi"))]),
      ),
    ])
    |> json.to_string
    |> dynamic_of
  rendered("fake", params)
  |> should.equal(Ok("[mcp:fake name=\"hi\"]\nx"))
}

pub fn a_meta_that_is_not_an_object_adds_nothing_test() -> Nil {
  let params =
    json.object([
      #("content", json.string("x")),
      #("meta", json.array([json.string("a")], fn(value) { value })),
    ])
    |> json.to_string
    |> dynamic_of
  rendered("fake", params) |> should.equal(Ok("[mcp:fake]\nx"))
}

pub fn a_header_keeps_at_most_sixteen_pairs_in_key_order_test() -> Nil {
  let pairs =
    list.map(integer_range(1, 20), fn(index) {
      #("k" <> int.to_string(index), "v")
    })
  let assert [header, _] =
    string.split(body(rendered("fake", params("x", pairs))), "\n")
  let expected =
    pairs
    |> list.map(fn(pair) { pair.0 })
    |> list.sort(string.compare)
    |> list.take(channels_wire.meta_limit)
    |> list.map(fn(key) { " " <> key <> "=\"v\"" })
    |> string.concat
  header |> should.equal("[mcp:fake" <> expected <> "]")
}

pub fn a_meta_key_longer_than_the_bound_is_dropped_test() -> Nil {
  rendered(
    "fake",
    params("x", [
      #(string.repeat("k", 65), "long"),
      #("ok", "4"),
    ]),
  )
  |> should.equal(Ok("[mcp:fake ok=\"4\"]\nx"))
}

pub fn a_meta_value_keeps_at_most_256_scalars_test() -> Nil {
  let value = string.repeat("é", 300)
  let assert [header, _] =
    string.split(body(rendered("fake", params("x", [#("k", value)]))), "\n")
  // The prefix, 256 scalars, and the closing quote and bracket.
  scalars.length(header)
  |> should.equal(scalars.length("[mcp:fake k=\"") + 256 + 2)
}

pub fn a_header_value_is_escaped_onto_its_line_test() -> Nil {
  let value = "a\\b\"c\nd\re"
  let escaped = "a\\\\b\\\"c\\nd\\re"
  channels_wire.render("fake", Event("body", [#("k", value)]))
  |> should.equal("[mcp:fake k=\"" <> escaped <> "\"]\nbody")
}

/// Whatever a server puts in its meta values, the header is the first line
/// and the content follows it untouched: a value cannot end the header or
/// start a line of its own.
pub fn any_meta_value_stays_inside_the_header_line_test() -> Nil {
  let texts =
    qcheck.string_from(qcheck.from_generators(
      qcheck.bounded_codepoint(0x20, 0x7E),
      list.map(["\n", "\r", "\"", "\\", "]", "["], fn(text) {
        let assert [codepoint] = string.to_utf_codepoints(text)
        qcheck.return(codepoint)
      }),
    ))
  use #(value, content) <- albedo_property.run(100, qcheck.tuple2(texts, texts))
  let text = body(rendered("fake", params(content, [#("k", value)])))
  let assert Ok(#(header, rest)) = string.split_once(text, "\n")
  assert string.starts_with(header, "[mcp:fake k=\"")
  assert string.ends_with(header, "\"]")
  assert !string.contains(header, "\r")
  assert rest == content
}

pub fn content_past_16384_scalars_is_cut_and_marked_test() -> Nil {
  let text = body(rendered("fake", params(string.repeat("x", 20_000), [])))
  let assert [header, ..] = string.split(text, "\n")
  header |> should.equal("[mcp:fake]")
  string.ends_with(text, "\n[truncated]") |> should.be_true
  // The header, a newline, `content_limit` scalars, and the marker.
  scalars.length(text)
  |> should.equal(scalars.length(header) + 1 + channels_wire.content_limit + 12)
}

pub fn a_notification_without_text_content_is_refused_test() -> Nil {
  let malformed = [
    // No params at all, as a server that pushed none sends.
    dynamic_of("null"),
    // Params that are not an object.
    dynamic_of("[\"not\", \"an\", \"object\"]"),
    // A content that is not text.
    dynamic_of("{\"content\":3}"),
    // No content at all.
    dynamic_of("{\"meta\":{\"chat_id\":\"C1\"}}"),
  ]
  list.each(malformed, fn(value) {
    channels_wire.event(value) |> should.equal(Error(Nil))
  })
}

/// The contract's content is any string, so an empty one is still an event:
/// its meta may be all it has to say.
pub fn an_empty_content_is_delivered_with_its_meta_test() -> Nil {
  rendered("fake", params("", [#("chat_id", "C1")]))
  |> should.equal(Ok("[mcp:fake chat_id=\"C1\"]\n"))
}
