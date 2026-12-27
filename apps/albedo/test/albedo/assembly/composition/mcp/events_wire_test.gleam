//// The Events extension on the client's wire (io.modelcontextprotocol/events,
//// c77b843): listing event types, polling them, and holding push streams
//// against the fake's Events server.
////
//// Defects: an events call sent to a server that never advertised the
//// extension, or to one that speaks an older revision; a per-request
//// `clientCapabilities.extensions` declaration left out; `events/list` paging
//// lost, its page bound or its whole-listing 256 KiB budget ignored, or a
//// duplicated event name accepted; a descriptor the client cannot poll kept
//// (webhook-only, non-object schema, repeated delivery mode); a bootstrap that
//// replays instead of starting from now; a poll that forgets `maxEvents` or
//// drops the cursor; a batch larger than 256 KiB, with more than 50
//// occurrences, or carrying another event type accepted; `resultType`, `data`
//// or a timestamp left unchecked; `maxAgeMs` not bounding replay; and an
//// `events/list_changed` notification not delivered when the client opted in.
////
//// Push delivery (ext-events `beta/events/events.mdx`, "Push-Based Delivery")
//// holds one `events/stream` request per subscription. Defects: a stream
//// request without `Mcp-Name`, its mirrored `Mcp-Param-*` header, the
//// per-request extension declaration, or the subscription's cursor; a request
//// that carries `maxEvents` or times out like an ordinary call; an occurrence
//// read before its `active`, with the wrong cursor, or routed to another
//// subscription; a refusal that loses the server's code; `terminated`, the
//// final result, or a recoverable `error` read as the wrong ending; a closed
//// stream left open on the server, or cancelled with a notification HTTP has
//// no use for; a stream that sends faster than it is read, or one message over
//// 256 KiB, left open; a stream whose connection died waiting for its
//// heartbeat deadline.

import albedo/assembly/composition/mcp/fake_events
import albedo/assembly/composition/mcp/fake_server.{type Fake}
import albedo/assembly/composition/mcp/payload
import albedo_clock
import albedo_ext_mcp/client
import albedo_ext_mcp/client/held_requests
import albedo_ext_mcp/events/events_wire
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub fn events_are_listed_across_pages_for_a_server_that_advertises_them_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "1"])
  let opened = fake_server.open(fake)
  assert events_wire.supports(opened)
  let assert Ok(settings) = events_wire.support(opened)
  assert events_wire.list_changed(settings)
  let assert Ok(events) = events_wire.list(opened, 5000)
  assert list.map(events, fn(event) { event.name })
    == ["email.received", "incident.created", "audit.appended"]
  let email = fake_events.descriptor(events, "email.received")
  assert email.delivery == ["poll"]
  assert email.description == "Fires when a new email arrives in the inbox"
  assert events_wire.pollable(email)
  // A webhook-only type is listed, and a poll client must refuse it.
  assert !events_wire.pollable(fake_events.descriptor(events, "audit.appended"))
  // Three pages of one descriptor each.
  let assert [first, ..] = fake_server.requests(fake, "events/list")
  assert list.length(fake_server.requests(fake, "events/list")) == 3
  // Every events request declares the extension it understands, per request.
  let assert Some(message) = first.message
  let meta =
    payload.field(message, "params", decode.dynamic)
    |> payload.field("_meta", decode.dynamic)
  let capabilities =
    payload.field(
      meta,
      "io.modelcontextprotocol/clientCapabilities",
      decode.dynamic,
    )
  let declared =
    payload.field(
      capabilities,
      "extensions",
      decode.dict(decode.string, decode.dynamic),
    )
  assert dict.keys(declared) == [events_wire.identifier]
  client.close(opened)
  fake_server.stop(fake)
}

pub fn events_poll_bootstraps_then_reads_occurrences_from_a_cursor_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  let opened = fake_server.open(fake)
  let assert Ok(events) = events_wire.list(opened, 5000)
  let descriptor = fake_events.descriptor(events, "email.received")
  let arguments =
    payload.parsed("{\"from\":\"*@example.com\",\"region\":\"eu\"}")
  // A null cursor bootstraps at the watermark, so nothing replays.
  let assert Ok(bootstrap) =
    events_wire.poll(opened, descriptor, arguments, None, None, 5000)
  assert bootstrap.events == []
  assert bootstrap.truncated == False
  assert bootstrap.has_more == False
  let assert Some(cursor) = bootstrap.cursor
  // An occurrence emitted after the bootstrap arrives on the next poll.
  let _ =
    fake_server.ask(
      fake,
      json.object([
        #(
          "emit_event",
          json.object([
            #("eventId", json.string("evt_1")),
            #("name", json.string("email.received")),
            #("timestamp", json.string("2026-02-19T15:30:00Z")),
            #("data", json.object([#("messageId", json.string("msg_xyz"))])),
          ]),
        ),
      ]),
    )
  let assert Ok(batch) =
    events_wire.poll(opened, descriptor, arguments, Some(cursor), None, 5000)
  let assert [event] = batch.events
  assert event.event_id == "evt_1"
  assert event.name == "email.received"
  assert event.timestamp == "2026-02-19T15:30:00Z"
  assert payload.field(event.data, "messageId", decode.string) == "msg_xyz"
  let assert Some(next) = batch.cursor
  assert next != cursor
  // The poll carries the fixed cap, the cursor, and the mirrored argument.
  let assert [bootstrap_post, poll_post] =
    fake_server.requests(fake, "events/poll")
  assert payload.field(
      fake_server.params(bootstrap_post),
      "maxEvents",
      decode.int,
    )
    == events_wire.max_events
  assert payload.is_null(payload.field(
    fake_server.params(bootstrap_post),
    "cursor",
    decode.dynamic,
  ))
  assert payload.field(fake_server.params(poll_post), "cursor", decode.string)
    == cursor
  assert poll_post.name_header == Some("email.received")
  assert dict.get(poll_post.params, "mcp-param-region") == Ok("eu")
  // The same cursor again sees the same occurrence: poll holds no state.
  let assert Ok(replay) =
    events_wire.poll(opened, descriptor, arguments, Some(cursor), None, 5000)
  assert list.map(replay.events, fn(occurrence) { occurrence.event_id })
    == ["evt_1"]
  client.close(opened)
  fake_server.stop(fake)
}

pub fn a_truncated_replay_reports_the_gap_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  let opened = fake_server.open(fake)
  let assert Ok(events) = events_wire.list(opened, 5000)
  let descriptor = fake_events.descriptor(events, "incident.created")
  let arguments = payload.parsed("{}")
  let assert Ok(bootstrap) =
    events_wire.poll(opened, descriptor, arguments, None, None, 5000)
  let assert Some(cursor) = bootstrap.cursor
  // Occurrences reach the history and then fall out of the replay window:
  // the server answers from a later position and says so with `truncated`.
  let _ =
    fake_server.ask(
      fake,
      json.object([
        #(
          "emit_event",
          json.object([
            #("eventId", json.string("evt_gone")),
            #("name", json.string("incident.created")),
            #("timestamp", json.string("2026-02-19T15:30:00Z")),
            #("data", json.object([])),
          ]),
        ),
      ]),
    )
  let _ = fake_server.ask(fake, json.object([#("event_gap", json.bool(True))]))
  let assert Ok(batch) =
    events_wire.poll(
      opened,
      descriptor,
      arguments,
      Some(cursor),
      Some(300_000),
      5000,
    )
  assert batch.truncated
  assert batch.events == []
  let assert Some(next) = batch.cursor
  assert next != cursor
  let assert [_, last] = fake_server.requests(fake, "events/poll")
  assert payload.field(fake_server.params(last), "maxAgeMs", decode.int)
    == 300_000
  client.close(opened)
  fake_server.stop(fake)
}

pub fn a_replay_window_skips_occurrences_older_than_max_age_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  let opened = fake_server.open(fake)
  let assert Ok(events) = events_wire.list(opened, 5000)
  let descriptor = fake_events.descriptor(events, "email.received")
  let arguments = payload.parsed("{}")
  let assert Ok(bootstrap) =
    events_wire.poll(opened, descriptor, arguments, None, None, 5000)
  let assert Some(cursor) = bootstrap.cursor
  // One occurrence from long ago and one from now.
  let old = "2020-01-01T00:00:00Z"
  let fresh = albedo_clock.format_rfc3339(albedo_clock.system_ms())
  list.each([#("evt_old", old), #("evt_fresh", fresh)], fn(occurrence) {
    let _ =
      fake_server.ask(
        fake,
        json.object([
          #(
            "emit_event",
            json.object([
              #("eventId", json.string(occurrence.0)),
              #("name", json.string("email.received")),
              #("timestamp", json.string(occurrence.1)),
              #("data", json.object([])),
            ]),
          ),
        ]),
      )
    Nil
  })
  // A five-minute window drops the old one and says the replay was cut.
  let assert Ok(batch) =
    events_wire.poll(
      opened,
      descriptor,
      arguments,
      Some(cursor),
      Some(300_000),
      5000,
    )
  assert batch.truncated
  assert list.map(batch.events, fn(event) { event.event_id }) == ["evt_fresh"]
  client.close(opened)
  fake_server.stop(fake)
}

fn a_poll_descriptor() -> events_wire.Descriptor {
  events_wire.Descriptor(
    name: "email.received",
    description: "",
    delivery: ["poll"],
    input_schema: dynamic.properties([]),
    payload_schema: dynamic.properties([]),
  )
}

pub fn a_legacy_server_is_never_asked_for_events_test() -> Nil {
  let fake = fake_server.start([])
  let opened = fake_server.open(fake)
  assert !events_wire.supports(opened)
  assert events_wire.list(opened, 2000) |> result.is_error
  assert events_wire.poll(
      opened,
      a_poll_descriptor(),
      dynamic.properties([]),
      None,
      None,
      2000,
    )
    |> result.is_error
  let pushed = events_wire.Descriptor(..a_poll_descriptor(), delivery: ["push"])
  assert events_wire.stream(
      opened,
      pushed,
      dynamic.properties([]),
      None,
      None,
      2000,
    )
    |> result.is_error
  assert !list.any(fake_server.seen(fake), fn(entry) {
    string.starts_with(fake_server.method(entry), "events/")
  })
  client.close(opened)
  fake_server.stop(fake)
}

pub fn a_modern_server_without_events_is_never_asked_test() -> Nil {
  let fake = fake_server.start(["--modern"])
  let opened = fake_server.open(fake)
  assert !events_wire.supports(opened)
  assert events_wire.list(opened, 2000)
    == Error(client.Invalid(
      "the MCP server does not advertise the Events extension",
    ))
  assert fake_server.requests(fake, "events/list") == []
  client.close(opened)
  fake_server.stop(fake)
}

pub fn an_unusable_result_type_or_occurrence_is_refused_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  let opened = fake_server.open(fake)
  let assert Ok(events) = events_wire.list(opened, 5000)
  let descriptor = fake_events.descriptor(events, "email.received")
  let _ =
    fake_server.ask(
      fake,
      json.object([#("event_result_type", json.string("input_required"))]),
    )
  assert events_wire.poll(
      opened,
      descriptor,
      dynamic.properties([]),
      None,
      None,
      5000,
    )
    |> result.is_error
  // A server error keeps its code and message.
  let _ =
    fake_server.ask(
      fake,
      json.object([
        #(
          "event_error",
          json.object([
            #("code", json.int(-32_023)),
            #("message", json.string("no such event type")),
          ]),
        ),
      ]),
    )
  let assert Error(client.Rejected(code, message)) =
    events_wire.poll(
      opened,
      descriptor,
      dynamic.properties([]),
      None,
      None,
      5000,
    )
  assert #(code, message) == #(-32_023, "no such event type")
  assert events_wire.failure_text(client.Rejected(code, message))
    == "the MCP server refused the request (-32023): no such event type"
  // An occurrence without `data` is malformed.
  let _ =
    fake_server.ask(
      fake,
      json.object([
        #(
          "emit_event",
          json.object([
            #("eventId", json.string("evt_2")),
            #("name", json.string("email.received")),
            #("timestamp", json.string("2026-02-19T15:30:00Z")),
          ]),
        ),
      ]),
    )
  let assert Ok(cursor) =
    decode.run(
      fake_server.ask(fake, json.object([#("event_cursor", json.null())])),
      decode.string,
    )
  assert events_wire.poll(
      opened,
      descriptor,
      dynamic.properties([]),
      Some(cursor),
      None,
      5000,
    )
    |> result.is_error
  client.close(opened)
  fake_server.stop(fake)
}

pub fn an_oversized_batch_and_a_webhook_only_type_are_refused_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  let opened = fake_server.open(fake)
  let assert Ok(events) = events_wire.list(opened, 5000)
  let descriptor = fake_events.descriptor(events, "email.received")
  let _ =
    fake_server.ask(fake, json.object([#("event_oversize", json.int(300_000))]))
  case
    events_wire.poll(
      opened,
      descriptor,
      dynamic.properties([]),
      None,
      None,
      5000,
    )
  {
    Error(client.Invalid(reason)) -> {
      assert string.contains(reason, "256 KiB")
    }
    other ->
      panic as {
        "expected an oversized batch to fail: " <> string.inspect(other)
      }
  }
  // A type that does not offer poll is refused before any request is sent.
  let before = list.length(fake_server.requests(fake, "events/poll"))
  assert events_wire.poll(
      opened,
      fake_events.descriptor(events, "audit.appended"),
      dynamic.properties([]),
      None,
      None,
      5000,
    )
    |> result.is_error
  assert list.length(fake_server.requests(fake, "events/poll")) == before
  client.close(opened)
  fake_server.stop(fake)
}

pub fn an_oversized_or_duplicated_catalogue_is_refused_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  let opened = fake_server.open(fake)
  // A descriptor list far past the 256 KiB budget is refused, not kept.
  let _ =
    fake_server.ask(
      fake,
      json.object([#("event_catalog_pad", json.int(300_000))]),
    )
  case events_wire.list(opened, 5000) {
    Error(client.Invalid(reason)) -> {
      assert string.contains(reason, "256 KiB")
    }
    other ->
      panic as {
        "expected an oversized catalogue to fail: " <> string.inspect(other)
      }
  }
  // The oversized catalogue is a one-off; clear it before the next case.
  let _ =
    fake_server.ask(fake, json.object([#("event_catalog_pad", json.int(0))]))
  // Two descriptors of the same name would make a header binding ambiguous.
  let same_type =
    json.object([
      #("name", json.string("a")),
      #("delivery", json.array(["poll"], json.string)),
      #("inputSchema", json.object([])),
      #("payloadSchema", json.object([])),
    ])
  let _ =
    fake_server.ask(
      fake,
      json.object([
        #(
          "event_types",
          json.array([same_type, same_type], fn(value) { value }),
        ),
      ]),
    )
  assert events_wire.list(opened, 5000)
    == Error(client.Invalid("events/list listed an event type twice"))
  // A descriptor whose schema is not an object, or whose delivery list
  // repeats or invents a mode, is malformed rather than quietly narrowed.
  let malformed = [
    "{\"name\":\"a\",\"delivery\":[\"poll\"],\"inputSchema\":\"x\",\"payloadSchema\":{}}",
    "{\"name\":\"a\",\"delivery\":[\"poll\"],\"inputSchema\":{},\"payloadSchema\":\"x\"}",
    "{\"name\":\"a\",\"delivery\":[\"poll\",\"poll\"],\"inputSchema\":{},\"payloadSchema\":{}}",
    "{\"name\":\"a\",\"delivery\":[\"carrier-pigeon\"],\"inputSchema\":{},\"payloadSchema\":{}}",
  ]
  list.each(malformed, fn(descriptor) {
    let _ =
      fake_server.ask(
        fake,
        json.object([
          #(
            "event_types",
            json.array([descriptor], fn(text) { payload.encoded(text) }),
          ),
        ]),
      )
    assert events_wire.list(opened, 5000) |> result.is_error
  })
  client.close(opened)
  fake_server.stop(fake)
}

pub fn an_occurrence_of_another_event_type_is_refused_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  let opened = fake_server.open(fake)
  let assert Ok(events) = events_wire.list(opened, 5000)
  let descriptor = fake_events.descriptor(events, "email.received")
  let _ =
    fake_server.ask(fake, json.object([#("event_mismatch", json.bool(True))]))
  assert events_wire.poll(
      opened,
      descriptor,
      dynamic.properties([]),
      None,
      None,
      5000,
    )
    == Error(client.Invalid(
      "events/poll returned an occurrence of another event type",
    ))
  client.close(opened)
  fake_server.stop(fake)
}

pub fn a_modern_events_server_has_its_list_changes_watched_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  let opened = fake_server.open(fake)
  let changed = process.new_subject()
  client.on_events_change(opened, fn() { process.send(changed, Nil) })
  let assert Ok(True) =
    decode.run(
      fake_server.ask(fake, json.object([#("streams", json.null())])),
      decode.bool,
    )
  // The listen request opted in to events list changes, and was acknowledged.
  fake_server.await(
    fn() {
      list.any(fake_server.requests(fake, "subscriptions/listen"), fn(entry) {
        case entry.message {
          Some(message) ->
            decode.run(
              message,
              decode.at(
                ["params", "notifications", "eventsListChanged"],
                decode.bool,
              ),
            )
            == Ok(True)
          None -> False
        }
      })
    },
    "the listen request did not opt in to events list changes",
    10_000,
  )
  let _ =
    fake_server.ask(
      fake,
      json.object([
        #(
          "push",
          json.object([
            #("jsonrpc", json.string("2.0")),
            #("method", json.string("notifications/events/list_changed")),
          ]),
        ),
      ]),
    )
  let assert Ok(Nil) = process.receive(changed, 10_000)
  client.close(opened)
  fake_server.stop(fake)
}

/// Events names schemas as JSON Schema, whose boolean forms are valid too.
pub fn boolean_event_schemas_are_preserved_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  let _ =
    fake_server.ask(
      fake,
      json.object([
        #(
          "event_types",
          payload.encoded(
            "[{\"name\":\"accept\",\"delivery\":[\"poll\"],\"inputSchema\":true,\"payloadSchema\":false},{\"name\":\"refuse\",\"delivery\":[\"poll\"],\"inputSchema\":false,\"payloadSchema\":true}]",
          ),
        ),
      ]),
    )
  let opened = fake_server.open(fake)
  let assert Ok(events) = events_wire.list(opened, 5000)
  let accept = fake_events.descriptor(events, "accept")
  let refuse = fake_events.descriptor(events, "refuse")
  assert decode.run(accept.input_schema, decode.bool) == Ok(True)
  assert decode.run(accept.payload_schema, decode.bool) == Ok(False)
  assert decode.run(refuse.input_schema, decode.bool) == Ok(False)
  assert decode.run(refuse.payload_schema, decode.bool) == Ok(True)
  client.close(opened)
  fake_server.stop(fake)
}

/// A burst must retain one invalidation, and rearming must accept a later one.
/// A ping on the same stream proves the earlier notifications were processed.
pub fn event_list_change_bursts_are_coalesced_until_rearmed_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  let opened = fake_server.open(fake)
  let changed = process.new_subject()
  client.on_events_change(opened, fn() { process.send(changed, Nil) })
  let assert Ok(True) =
    decode.run(
      fake_server.ask(fake, json.object([#("streams", json.null())])),
      decode.bool,
    )
  let notification =
    json.object([
      #("jsonrpc", json.string("2.0")),
      #("method", json.string("notifications/events/list_changed")),
    ])
  let burst = fn(marker: String) {
    let _ = fake_server.ask(fake, json.object([#("push", notification)]))
    let _ = fake_server.ask(fake, json.object([#("push", notification)]))
    let _ =
      fake_server.ask(
        fake,
        json.object([
          #(
            "push",
            json.object([
              #("jsonrpc", json.string("2.0")),
              #("id", json.string(marker)),
              #("method", json.string("ping")),
            ]),
          ),
        ]),
      )
    let answered =
      fake_server.ask(fake, json.object([#("answer", json.string(marker))]))
    assert payload.field(answered, "id", decode.string) == marker
    assert process.receive(changed, 0) == Ok(Nil)
    assert process.receive(changed, 0) == Error(Nil)
  }
  burst("events-before-refresh")
  client.on_events_change(opened, fn() { process.send(changed, Nil) })
  burst("events-after-rearm")
  client.close(opened)
  fake_server.stop(fake)
}

/// The next notice a stream sends, waiting for it.
fn next_notice(stream: events_wire.Stream) -> events_wire.Notice {
  let assert Ok(message) = events_wire.receive(stream, 10_000)
  events_wire.take(stream, message)
}

/// How many messages a stream sends before it ends, read without taking any,
/// and how it ended, if it did.
fn unread(
  stream: events_wire.Stream,
  count: Int,
) -> #(Int, Option(Result(Dynamic, client.Failure))) {
  case events_wire.receive(stream, 10_000) {
    Ok(held_requests.Notified(..)) -> unread(stream, count + 1)
    Ok(held_requests.Ended(end)) -> #(count, Some(end))
    Error(Nil) -> #(count, None)
  }
}

fn closed_streams(fake: Fake, count: Int) -> Bool {
  fake_server.ask(fake, json.object([#("closed_streams", json.null())]))
  == dynamic.int(count)
}

pub fn a_push_stream_that_outruns_its_reader_is_cancelled_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  fake_events.offer_push(fake)
  let opened = fake_server.open(fake)
  let assert Ok(events) = events_wire.list(opened, 5000)
  let descriptor = fake_events.descriptor(events, "email.received")
  let open_one = fn() {
    let assert Ok(#(stream, _)) =
      events_wire.stream(
        opened,
        descriptor,
        payload.parsed("{}"),
        None,
        None,
        5000,
      )
    stream
  }
  let flood = fn(count, pad) {
    let flood = [#("flood", json.int(count)), #("pad", json.int(pad))]
    fake_events.signal(fake, json.object(flood))
  }
  let intake = events_wire.stream_intake
  let overrun =
    Error(client.Lost("the MCP server sent faster than its stream was read"))
  // More unread messages than the intake allows: the reader is handed that
  // many, then the end, and the server sees its stream closed.
  let stream = open_one()
  flood(intake.notices + 50, 0)
  assert unread(stream, 0) == #(intake.notices, Some(overrun))
  // The server notices the close when it next writes to the stream.
  fake_server.await(
    fn() {
      fake_events.emit_email(fake, "evt_after")
      closed_streams(fake, 1)
    },
    "the stream was left open",
    10_000,
  )
  // More unread bytes: 200 KB messages pass 1 MiB at the sixth.
  let stream = open_one()
  flood(8, 200_000)
  assert unread(stream, 0) == #(5, Some(overrun))
  // A message over 256 KiB breaks the stream before it is decoded.
  let stream = open_one()
  flood(1, 300_000)
  let assert #(0, Some(Error(client.Lost(_)))) = unread(stream, 0)
  client.close(opened)
  fake_server.stop(fake)
}

pub fn a_push_stream_ends_at_once_when_its_connection_dies_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  fake_events.offer_push(fake)
  let opened = fake_server.open(fake)
  let assert Ok(events) = events_wire.list(opened, 5000)
  let descriptor = fake_events.descriptor(events, "email.received")
  let assert Ok(#(stream, _)) =
    events_wire.stream(
      opened,
      descriptor,
      payload.parsed("{}"),
      None,
      None,
      5000,
    )
  // A stream worker that crashes takes its linked connection with it; the
  // stream ends then, not three 30 s heartbeats later.
  process.kill(client.pid(opened))
  assert events_wire.receive(stream, 1000)
    == Ok(held_requests.Ended(Error(client.Lost("the MCP connection ended"))))
  fake_server.stop(fake)
}

/// Takes the next `count` notices, each a heartbeat at the first watermark.
fn quiet_heartbeats(stream: events_wire.Stream, count: Int) -> Nil {
  case count {
    0 -> Nil
    _ -> {
      let assert events_wire.Heartbeat(Some("cursor-0")) = next_notice(stream)
      quiet_heartbeats(stream, count - 1)
    }
  }
}

pub fn a_push_stream_is_confirmed_then_delivers_occurrences_with_their_cursor_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  fake_events.offer_push(fake)
  let _ =
    fake_server.ask(fake, json.object([#("event_heartbeat_ms", json.int(200))]))
  // A client that works for a session names it on the stream request too.
  let assert Ok(opened) =
    client.start_for(
      fake_server.transport(fake),
      10_000,
      process.self(),
      Some(client.identity("s-1", "my session")),
      [],
    )
  let assert Ok(events) = events_wire.list(opened, 5000)
  let descriptor = fake_events.descriptor(events, "email.received")
  assert events_wire.delivery(descriptor) == Ok(events_wire.Push)
  let arguments = payload.parsed("{\"region\":\"eu\"}")
  // The wait for the confirmation bounds only that: the stream it confirms
  // stays open past it.
  let assert Ok(#(stream, confirmed)) =
    events_wire.stream(opened, descriptor, arguments, None, None, 1000)
  // A null cursor starts at the watermark, so the confirmation replays
  // nothing and is due again once the stream would count as dead.
  assert confirmed.events == []
  assert confirmed.cursor == Some("cursor-0")
  assert confirmed.truncated == False
  assert stream.heartbeat_ms == 1000
  assert confirmed.next_poll_ms == 3000
  let assert [post] = fake_server.requests(fake, "events/stream")
  assert post.method_header == Some("events/stream")
  assert post.name_header == Some("email.received")
  assert post.version == Some(fake_server.modern)
  assert dict.get(post.params, "mcp-param-region") == Ok("eu")
  let params = fake_server.params(post)
  fake_server.assert_session_named(params, "s-1", "my session")
  assert payload.is_null(payload.field(params, "cursor", decode.dynamic))
  assert payload.field(params, "arguments", decode.dynamic) == arguments
  assert decode.run(params, decode.at(["maxEvents"], decode.int))
    |> result.is_error
  let declared =
    payload.field(params, "_meta", decode.dynamic)
    |> payload.field(
      "io.modelcontextprotocol/clientCapabilities",
      decode.dynamic,
    )
    |> payload.field("extensions", decode.dict(decode.string, decode.dynamic))
  assert dict.keys(declared) == [events_wire.identifier]
  // A quiet stream sends heartbeats at the watermark, then each occurrence
  // with the position after it. Seven heartbeats 200 ms apart arrive only if
  // the stream outlived the 1000 ms wait for its confirmation.
  quiet_heartbeats(stream, 7)
  fake_events.emit_email(fake, "evt_1")
  let assert events_wire.Occurred(event, Some("cursor-1")) =
    skip_heartbeats(stream)
  assert event.event_id == "evt_1"
  assert payload.field(event.data, "subject", decode.string) == "evt_1"
  // Closing the response is the cancellation over HTTP: no notification.
  events_wire.close(stream, "unsubscribed")
  fake_server.await(
    fn() {
      fake_server.ask(fake, json.object([#("closed_streams", json.null())]))
      == dynamic.int(1)
    },
    "the server never saw the stream close",
    10_000,
  )
  assert fake_server.requests(fake, "notifications/cancelled") == []
  client.close(opened)
  fake_server.stop(fake)
}

fn skip_heartbeats(stream: events_wire.Stream) -> events_wire.Notice {
  case next_notice(stream) {
    events_wire.Heartbeat(_) -> skip_heartbeats(stream)
    notice -> notice
  }
}

pub fn a_push_stream_reports_how_the_server_ended_it_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  let opened = fake_server.open(fake)
  let assert Ok(events) = events_wire.list(opened, 5000)
  // A type that only polls is refused before anything is sent.
  let polled = fake_events.descriptor(events, "email.received")
  let assert Error(client.Invalid(_)) =
    events_wire.stream(opened, polled, payload.parsed("{}"), None, None, 5000)
  assert fake_server.requests(fake, "events/stream") == []
  fake_events.offer_push(fake)
  let assert Ok(events) = events_wire.list(opened, 5000)
  let descriptor = fake_events.descriptor(events, "email.received")
  // An invalid subscription is answered at once, with the server's code.
  let unknown = events_wire.Descriptor(..descriptor, name: "gone.away")
  assert events_wire.stream(
      opened,
      unknown,
      payload.parsed("{}"),
      None,
      None,
      5000,
    )
    == Error(client.Rejected(-32_023, "no such event type"))
  let open_one = fn() {
    let assert Ok(#(stream, _)) =
      events_wire.stream(
        opened,
        descriptor,
        payload.parsed("{}"),
        None,
        None,
        5000,
      )
    stream
  }
  // A recoverable error keeps the stream; `terminated` ends it with the
  // server's error.
  let stream = open_one()
  let error = "{\"code\":-32603,\"message\":\"UpstreamError\"}"
  fake_events.signal(
    fake,
    json.object([#("notifications/events/error", payload.encoded(error))]),
  )
  assert next_notice(stream) == events_wire.Alive
  let forbidden = "{\"code\":-32024,\"message\":\"Forbidden\"}"
  fake_events.signal(
    fake,
    json.object([
      #("notifications/events/terminated", payload.encoded(forbidden)),
    ]),
  )
  assert next_notice(stream)
    == events_wire.Over(Error(client.Rejected(-32_024, "Forbidden")))
  // The final result is a graceful end.
  let stream = open_one()
  fake_events.signal(fake, json.object([#("result", json.null())]))
  assert next_notice(stream) == events_wire.Over(Ok(Nil))
  // A cursor that fell out of the replay window opens at a fresh one, and
  // the confirmation says history was skipped.
  fake_events.emit_email(fake, "evt_gone")
  let _ = fake_server.ask(fake, json.object([#("event_gap", json.bool(True))]))
  let assert Ok(#(_, confirmed)) =
    events_wire.stream(
      opened,
      descriptor,
      payload.parsed("{}"),
      Some("cursor-0"),
      None,
      5000,
    )
  assert confirmed.truncated
  assert confirmed.cursor == Some("cursor-1")
  client.close(opened)
  fake_server.stop(fake)
}
