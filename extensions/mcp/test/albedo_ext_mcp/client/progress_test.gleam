//// What one `notifications/progress` params value reports
//// (2026-07-28 basic/patterns/progress): an integer token, a number a float
//// holds exactly, an optional numeric total, and a message bounded to one
//// short line, since the server is untrusted.

import albedo_bytes/scalars
import albedo_ext_mcp/protocol/progress.{Progress}
import albedo_property
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck

/// The largest integer a float holds exactly.
const largest_exact = 9_007_199_254_740_992

fn params(fields: List(#(String, json.Json))) -> Dynamic {
  let assert Ok(value) =
    json.parse(json.to_string(json.object(fields)), decode.dynamic)
  value
}

/// Unicode 16's control characters (general category Cc) and its
/// Bidi_Control property (PropList.txt), written out here rather than read
/// from `progress`, so an omission there cannot hide here.
const control_ranges = [#(0x00, 0x1F), #(0x7F, 0x9F)]

const bidi_controls = [
  0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067,
  0x2068, 0x2069,
]

/// The line and paragraph separators (Zl, Zp).
const separators = [0x2028, 0x2029]

/// The characters a message must not carry.
fn forbidden(code: Int) -> Bool {
  list.any(control_ranges, fn(range) { code >= range.0 && code <= range.1 })
  || list.contains(bidi_controls, code)
  || list.contains(separators, code)
}

/// The scalars that open an escape sequence: ESC, and the C1 forms of CSI,
/// OSC, DCS, SOS, PM and APC (ECMA-48).
const introducers = [0x1B, 0x9B, 0x9D, 0x90, 0x98, 0x9E, 0x9F]

fn message_of(text: String) -> option.Option(String) {
  let assert Ok(#(_, reported)) =
    progress.notification(
      params([
        #("progressToken", json.int(1)),
        #("progress", json.int(1)),
        #("message", json.string(text)),
      ]),
    )
  reported.message
}

fn codes(text: String) -> List(Int) {
  string.to_utf_codepoints(text) |> list.map(string.utf_codepoint_to_int)
}

/// Text drawn from printable ASCII, every forbidden character that opens no
/// escape sequence, and wider scalars, long enough to pass the limit.
fn texts() -> qcheck.Generator(String) {
  let forbidden_codes =
    list.flat_map(control_ranges, fn(range) {
      int.range(from: range.0, to: range.1 + 1, with: [], run: list.prepend)
    })
    |> list.append(bidi_controls)
    |> list.append(separators)
    |> list.filter(fn(code) { !list.contains(introducers, code) })
  qcheck.string_from(qcheck.from_generators(
    qcheck.bounded_codepoint(0x20, 0x7E),
    list.map(list.append(forbidden_codes, [0xE9, 0x1F600]), codepoint),
  ))
  |> qcheck.map(fn(text) { string.repeat(text, 3) })
}

fn codepoint(code: Int) -> qcheck.Generator(UtfCodepoint) {
  let assert Ok(point) = string.utf_codepoint(code)
  qcheck.return(point)
}

/// One terminal escape sequence: a control sequence (ESC [ or CSI) with its
/// parameters and final byte, or an OSC string ended by BEL, ESC \ or ST.
fn escapes() -> qcheck.Generator(String) {
  let parameters =
    qcheck.string_from(
      qcheck.from_generators(qcheck.bounded_codepoint(0x30, 0x39), [
        codepoint(0x3B),
      ]),
    )
  let control =
    qcheck.map3(
      qcheck.from_generators(qcheck.return("\u{1B}["), [qcheck.return("\u{9B}")]),
      parameters,
      qcheck.bounded_codepoint(0x40, 0x7E),
      fn(open, middle, final) {
        open <> middle <> string.from_utf_codepoints([final])
      },
    )
  let osc =
    qcheck.map2(
      qcheck.string_from(qcheck.bounded_codepoint(0x20, 0x7E)),
      qcheck.from_generators(qcheck.return("\u{07}"), [
        qcheck.return("\u{1B}\\"),
        qcheck.return("\u{9C}"),
      ]),
      fn(payload, close) { "\u{1B}]" <> payload <> close },
    )
  qcheck.from_generators(control, [osc])
}

/// Whatever a server puts in a message, the client keeps one line of at most
/// `message_limit` scalars: the visible characters of the first that many, in
/// order, and nothing when there are none.
pub fn any_message_reaches_the_client_as_one_bounded_line_test() -> Nil {
  use text <- albedo_property.run(200, texts())
  let head = codes(scalars.take(text, progress.message_limit))
  let shown = list.filter(head, fn(code) { !forbidden(code) && code != 0x20 })
  case message_of(text) {
    None -> {
      assert shown == []
    }
    Some(line) -> {
      assert !list.any(codes(line), forbidden)
      assert scalars.length(line) <= progress.message_limit
      assert string.trim(line) == line
      assert list.filter(codes(line), fn(code) { code != 0x20 }) == shown
    }
  }
}

/// A server's terminal escape sequence leaves nothing behind: not its
/// parameters as text, and not the text around it changed.
pub fn an_escape_sequence_is_dropped_whole_test() -> Nil {
  let plain = qcheck.string_from(qcheck.bounded_codepoint(0x20, 0x7E))
  use #(before, escape, after) <- albedo_property.run(
    200,
    qcheck.tuple3(plain, escapes(), plain),
  )
  assert message_of(before <> escape <> after) == message_of(before <> after)
}

pub fn a_colour_reset_around_a_word_leaves_the_word_test() -> Nil {
  assert message_of("\u{1B}[31mred\u{1B}[0m and \u{1B}]8;;x\u{07}link")
    == Some("red and link")
}

pub fn a_short_plain_message_is_kept_as_sent_test() -> Nil {
  let plain = qcheck.string_from(qcheck.bounded_codepoint(0x21, 0x7E))
  use text <- albedo_property.run(100, plain)
  let text = scalars.take(text, progress.message_limit)
  let expected = case text {
    "" -> None
    text -> Some(text)
  }
  assert message_of(text) == expected
}

pub fn progress_and_total_are_read_as_the_numbers_sent_test() -> Nil {
  let near_bound =
    qcheck.bounded_int(0, 1000) |> qcheck.map(fn(n) { largest_exact - n })
  let exact =
    qcheck.from_generators(qcheck.bounded_int(-1_000_000, 1_000_000), [
      near_bound,
      near_bound |> qcheck.map(int.negate),
    ])
  use #(token, whole, fraction) <- albedo_property.run(
    100,
    qcheck.tuple3(qcheck.uniform_int(), exact, qcheck.float()),
  )
  let assert Ok(#(read_token, reported)) =
    progress.notification(
      params([
        #("progressToken", json.int(token)),
        #("progress", json.int(whole)),
        #("total", json.float(fraction)),
      ]),
    )
  assert read_token == token
  assert reported == Progress(int.to_float(whole), Some(fraction), None)
}

pub fn a_notification_without_an_integer_token_or_a_number_is_refused_test() -> Nil {
  let refused = [
    [#("progress", json.int(1))],
    [#("progressToken", json.string("1")), #("progress", json.int(1))],
    [#("progressToken", json.float(1.0)), #("progress", json.int(1))],
    [#("progressToken", json.int(1))],
    [#("progressToken", json.int(1)), #("progress", json.string("1"))],
    [#("progressToken", json.int(1)), #("progress", json.null())],
  ]
  list.each(refused, fn(fields) {
    assert progress.notification(params(fields)) == Error(Nil)
  })
}

pub fn a_progress_past_what_a_float_holds_exactly_is_refused_test() -> Nil {
  let assert Ok(beyond) =
    json.parse(
      "{\"progressToken\":1,\"progress\":"
        <> int.to_string(largest_exact + 1)
        <> "}",
      decode.dynamic,
    )
  assert progress.notification(beyond) == Error(Nil)
  let assert Ok(huge) =
    json.parse(
      "{\"progressToken\":1,\"progress\":1" <> string.repeat("0", 400) <> "}",
      decode.dynamic,
    )
  assert progress.notification(huge) == Error(Nil)
}

pub fn a_total_or_message_of_the_wrong_kind_is_dropped_test() -> Nil {
  let assert Ok(#(1, reported)) =
    progress.notification(
      params([
        #("progressToken", json.int(1)),
        #("progress", json.float(0.5)),
        #("total", json.string("ten")),
        #("message", json.int(3)),
      ]),
    )
  assert reported == Progress(0.5, None, None)
}
