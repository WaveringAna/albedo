//// Descriptor policy in `events_wire`: descriptions longer than 4096 UTF-8
//// bytes are truncated cleanly on a Unicode scalar boundary without slicing
//// inside a multibyte character. Push streams: a run of notices folds into
//// the batch a poll would have returned, a cursor that is absent or null is
//// no position, a heartbeat grant is kept as granted above the one-second
//// floor, and a malformed reserved notification is an unusable answer while
//// an unknown one is ignored.

import albedo_bytes
import albedo_ext_mcp/client
import albedo_ext_mcp/client/held_requests
import albedo_ext_mcp/events/events_wire
import albedo_property
import gleam/bit_array
import gleam/dynamic
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import qcheck

pub fn descriptor_description_truncates_on_utf8_scalar_boundary_test() -> Nil {
  let scalar_gen =
    qcheck.from_generators(qcheck.return("é"), [
      qcheck.return("€"),
      qcheck.return("😀"),
      qcheck.return("字"),
    ])
  let case_gen =
    qcheck.tuple3(
      qcheck.bounded_int(4090, 4100),
      scalar_gen,
      qcheck.bounded_int(0, 3),
    )

  use #(fill, scalar, tail_count) <- albedo_property.run(80, case_gen)
  let raw_desc =
    string.repeat("a", fill)
    <> scalar
    <> string.repeat("b", tail_count)
    <> scalar
  let payload_json =
    json.object([
      #("name", json.string("event.created")),
      #("description", json.string(raw_desc)),
      #("delivery", json.array(["poll"], json.string)),
      #("inputSchema", json.object([#("type", json.string("object"))])),
      #("payloadSchema", json.object([#("type", json.string("object"))])),
    ])
    |> json.to_string
  let assert Ok(payload) = json.parse(payload_json, decode.dynamic)
  let assert Ok(Some(descriptor)) = events_wire.decode_descriptor(payload)
  assert is_max_utf8_prefix(raw_desc, descriptor.description, 4096)
}

fn is_max_utf8_prefix(full: String, kept: String, limit: Int) -> Bool {
  let kept_size = string.code_unit_size(kept)
  let kept_bytes = <<kept:utf8>>
  let valid_utf8 = albedo_bytes.utf8(kept_bytes) == Ok(kept)
  case <<full:utf8>> {
    <<head:bytes-size(kept_size), rest:bytes>>
      if valid_utf8 && kept_size <= limit && head == kept_bytes
    ->
      case rest {
        <<>> -> True
        <<next:utf8_codepoint, _:bytes>> ->
          kept_size + bit_array.byte_size(<<next:utf8_codepoint>>) > limit
        _ -> False
      }
    _ -> False
  }
}

/// A run of stream notices adds up to one batch to settle: its occurrences in
/// order, the last position any notice gave, and a gap when any `active`
/// reported one. The last grant wins, nothing after the end counts, and no
/// position means no batch. The model reads the run as a list; `gather`
/// folds it.
pub fn gathered_notices_keep_order_position_and_gap_test() -> Nil {
  let notices = qcheck.generic_list(notice_gen(), qcheck.bounded_int(0, 8))
  use notices <- albedo_property.run(300, notices)
  let gathered = events_wire.gather(1000, notices)
  let counted =
    list.take_while(notices, fn(notice) {
      case notice {
        events_wire.Over(_) -> False
        _ -> True
      }
    })
  let positions = list.filter_map(counted, position)
  case gathered.batch, list.last(positions) {
    None, Error(Nil) -> Nil
    Some(batch), Ok(cursor) -> {
      assert batch.cursor == cursor
      assert batch.events == list.filter_map(counted, occurrence)
      assert batch.truncated == list.any(counted, gap)
      assert batch.next_poll_ms == events_wire.quiet_ms(gathered.heartbeat_ms)
    }
    _, _ -> panic as "a batch exactly when a notice gave a position"
  }
  let grants = list.filter_map(counted, grant)
  assert gathered.heartbeat_ms == list.last(grants) |> result.unwrap(1000)
  let ends =
    list.filter_map(notices, fn(notice) {
      case notice {
        events_wire.Over(end) -> Ok(end)
        _ -> Error(Nil)
      }
    })
  assert gathered.over == option.from_result(list.first(ends))
}

fn notice_gen() -> qcheck.Generator(events_wire.Notice) {
  let cursor =
    qcheck.from_generators(qcheck.return(None), [
      qcheck.return(Some("c1")),
      qcheck.return(Some("c2")),
    ])
  let event =
    qcheck.map(qcheck.bounded_int(1, 3), fn(n) {
      events_wire.Occurrence(
        "evt-" <> int.to_string(n),
        "tick",
        "2026-12-07T12:00:00Z",
        dynamic.properties([]),
      )
    })
  qcheck.from_generators(
    qcheck.map(
      qcheck.tuple3(cursor, qcheck.bool(), qcheck.bounded_int(1, 3)),
      fn(active) { events_wire.Active(active.0, active.1, active.2 * 1000) },
    ),
    [
      qcheck.map(qcheck.tuple2(event, cursor), fn(pair) {
        events_wire.Occurred(pair.0, pair.1)
      }),
      qcheck.map(cursor, events_wire.Heartbeat),
      qcheck.return(events_wire.Alive),
      qcheck.return(events_wire.Over(Ok(Nil))),
      qcheck.return(events_wire.Over(Error(client.Lost("gone")))),
    ],
  )
}

fn position(notice: events_wire.Notice) -> Result(Option(String), Nil) {
  case notice {
    events_wire.Active(cursor, ..)
    | events_wire.Occurred(_, cursor)
    | events_wire.Heartbeat(cursor) -> Ok(cursor)
    _ -> Error(Nil)
  }
}

fn occurrence(
  notice: events_wire.Notice,
) -> Result(events_wire.Occurrence, Nil) {
  case notice {
    events_wire.Occurred(event, _) -> Ok(event)
    _ -> Error(Nil)
  }
}

fn gap(notice: events_wire.Notice) -> Bool {
  case notice {
    events_wire.Active(_, truncated, _) -> truncated
    _ -> False
  }
}

fn grant(notice: events_wire.Notice) -> Result(Int, Nil) {
  case notice {
    events_wire.Active(_, _, heartbeat_ms) -> Ok(heartbeat_ms)
    _ -> Error(Nil)
  }
}

/// A stream message's `cursor` may be absent, null, or a position: absent
/// reads as null (the extension's "Absent means null"), and neither is a
/// position to save.
pub fn an_absent_or_null_stream_cursor_is_no_position_test() -> Nil {
  let forms =
    qcheck.tuple2(
      qcheck.bounded_int(0, 2),
      qcheck.non_empty_string_from(qcheck.alphanumeric_ascii_codepoint()),
    )
  use #(form, text) <- albedo_property.run(100, forms)
  let cursor = case form {
    0 -> []
    1 -> [#("cursor", json.null())]
    _ -> [#("cursor", json.string(text))]
  }
  let params = parsed(cursor)
  let heard = heard("notifications/events/heartbeat", params)
  let expected = case form {
    2 -> Some(text)
    _ -> None
  }
  assert heard == events_wire.Heartbeat(expected)
}

/// The extension makes the server's `heartbeatMs` grant authoritative: it is
/// kept as granted, hours included, and only a grant under a second is
/// waited for as a second.
pub fn a_heartbeat_grant_is_kept_as_granted_test() -> Nil {
  let grants =
    qcheck.from_generators(qcheck.bounded_int(1, 5000), [
      qcheck.bounded_int(3_600_001, 1_000_000_000_000),
    ])
  use granted <- albedo_property.run(200, grants)
  let params =
    parsed([#("cursor", json.null()), #("heartbeatMs", json.int(granted))])
  let assert events_wire.Active(None, False, heartbeat_ms) =
    heard("notifications/events/active", params)
  assert heartbeat_ms == int.max(granted, 1000)
  assert events_wire.quiet_ms(heartbeat_ms) == 3 * heartbeat_ms
}

/// `notifications/events/error` carries a JSON-RPC error object: a
/// well-formed one keeps the stream alive and a malformed one is an unusable
/// answer. A notification this client does not know is ignored for forward
/// compatibility, whatever it carries.
pub fn reserved_notifications_are_validated_and_unknown_ones_ignored_test() -> Nil {
  let errors =
    qcheck.from_generators(
      qcheck.return(#(json.object([#("code", json.int(-32_603))]), False)),
      [
        qcheck.return(#(json.string("UpstreamError"), False)),
        qcheck.return(#(
          json.object([
            #("code", json.string("-32603")),
            #("message", json.string("UpstreamError")),
          ]),
          False,
        )),
        qcheck.map(qcheck.bounded_int(-32_768, -32_000), fn(code) {
          #(
            json.object([
              #("code", json.int(code)),
              #("message", json.string("UpstreamError")),
            ]),
            True,
          )
        }),
      ],
    )
  use #(error, well_formed) <- albedo_property.run(100, errors)
  let params = parsed([#("error", error)])
  let expected = case well_formed {
    True -> events_wire.Alive
    False ->
      events_wire.Over(
        Error(client.Invalid(
          "events/stream sent a malformed notifications/events/error",
        )),
      )
  }
  assert heard("notifications/events/error", params) == expected
  assert heard("notifications/events/progress", params) == events_wire.Alive
}

fn parsed(fields: List(#(String, json.Json))) -> dynamic.Dynamic {
  let assert Ok(params) =
    json.object([#("_meta", json.object([])), ..fields])
    |> json.to_string
    |> json.parse(decode.dynamic)
  params
}

fn heard(method: String, params: dynamic.Dynamic) -> events_wire.Notice {
  events_wire.notice(held_requests.Notified(method, params, 0), "tick")
}
