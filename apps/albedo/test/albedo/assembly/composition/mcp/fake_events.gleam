//// The fake server's Events extension: the event types it offers, the
//// occurrences it sends, and the push streams it holds.

import albedo/assembly/composition/mcp/fake_server.{type Fake}
import albedo/assembly/composition/mcp/payload
import albedo_ext_mcp/events/events_wire
import gleam/dynamic/decode
import gleam/json
import gleam/list

/// A 2026-07-28 fake that serves Events, with `extra` flags.
pub fn start(extra: List(String)) -> Fake {
  fake_server.start(["--modern", "--events", ..extra])
}

/// The listed event type called `name`.
pub fn descriptor(
  events: List(events_wire.Descriptor),
  name: String,
) -> events_wire.Descriptor {
  let assert Ok(found) = list.find(events, fn(event) { event.name == name })
  found
}

/// The fake's catalogue with `email.received` offered by push and poll, its
/// `region` argument mirrored into a header.
pub fn offer_push(fake: Fake) -> Nil {
  offer(fake, "[\"push\",\"poll\"]")
}

/// The fake's catalogue with `email.received` offered by the modes in
/// `delivery`, a JSON array.
pub fn offer(fake: Fake, delivery: String) -> Nil {
  let _ =
    fake_server.ask(
      fake,
      json.object([#("event_types", email_types(delivery))]),
    )
  Nil
}

/// A catalogue of `email.received` alone, offered by the modes in
/// `delivery`, a JSON array.
pub fn email_types(delivery: String) -> json.Json {
  let descriptor =
    "{\"name\":\"email.received\",\"description\":\"mail\",\"delivery\":"
    <> delivery
    <> ",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"region\":{\"type\":\"string\",\"x-mcp-header\":\"Region\"}}},\"payloadSchema\":{\"type\":\"object\"}}"
  json.array([descriptor], payload.encoded)
}

/// Adds an `email.received` occurrence `id` to the fake's history.
pub fn emit_email(fake: Fake, id: String) -> Nil {
  let occurrence =
    "{\"eventId\":\""
    <> id
    <> "\",\"name\":\"email.received\",\"timestamp\":\"2026-11-25T15:00:00Z\",\"data\":{\"subject\":\""
    <> id
    <> "\"}}"
  let _ =
    fake_server.ask(
      fake,
      json.object([#("emit_event", payload.encoded(occurrence))]),
    )
  Nil
}

/// Has every open push stream act on `signal` once.
pub fn signal(fake: Fake, signal: json.Json) -> Nil {
  let _ = fake_server.ask(fake, json.object([#("stream_signal", signal)]))
  Nil
}

/// Whether `count` push streams are open, waiting for them.
pub fn open_streams(fake: Fake, count: Int) -> Bool {
  decode.run(
    fake_server.ask(fake, json.object([#("event_streams", json.int(count))])),
    decode.bool,
  )
  == Ok(True)
}
