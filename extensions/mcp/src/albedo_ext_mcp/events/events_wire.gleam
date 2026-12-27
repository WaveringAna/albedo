//// Wire for the MCP Events extension (identifier
//// `io.modelcontextprotocol/events`, protocol 2026-07-28 and later), pinned
//// to the beta specification in
//// modelcontextprotocol/ext-events `specification/beta/events/events.mdx`
//// (c77b843). A descriptor is read with `events/list`, and one subscription
//// is delivered by push, a held `events/stream` whose notifications carry
//// its request id in `_meta["io.modelcontextprotocol/subscriptionId"]`, when
//// its event type offers that, else polled with `events/poll`. Webhooks are
//// out of scope.
////
//// Types stay typed inside the extension: JSON is decoded at this boundary
//// only, every list of text the server sends is bounded before it is kept, and
//// a server that speaks an older revision, or does not advertise the
//// extension, is refused rather than asked.

import albedo_bytes/scalars
import albedo_clock
import albedo_env/log
import albedo_ext_mcp/client
import albedo_ext_mcp/client/held_requests
import albedo_ext_mcp/protocol/param_headers
import albedo_model
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string

/// The extension identifier a client declares and a server advertises.
pub const identifier = client.events_extension

/// Descriptors one `events/list` may keep.
const max_descriptors = 256

/// Pages an `events/list` may take before its cursor is not believed.
const max_pages = 16

/// The `maxEvents` every `events/poll` asks for.
pub const max_events = 50

/// The largest `events/poll` result, in bytes of its JSON text.
const max_response_bytes = 262_144

const max_name_bytes = 256

const max_description_bytes = 4096

const max_event_id_bytes = 4096

const max_cursor_bytes = 4096

const max_timestamp_bytes = 128

const poll_mode = "poll"

const push_mode = "push"

/// A granted heartbeat below this is waited for as if it were this long, so a
/// server cannot make a stream count as dead between two messages it sends at
/// once.
const min_heartbeat_ms = 1000

/// The longest grant kept as granted, which the extension makes
/// authoritative: three intervals past now still fit the 64-bit integers a
/// subscription's next time is stored in.
const max_heartbeat_ms = 3_000_000_000_000_000_000

/// How far the reader of a stream may fall behind before the stream is
/// cancelled as overrun: 256 unread messages or 1 MiB of them, and 256 KiB
/// for any one, the most an `events/poll` result may take.
pub const stream_intake =
  held_requests.Intake(
    notices: 256,
    bytes: 1_048_576,
    notice_bytes: max_response_bytes,
  )

const default_poll_ms = 30_000

/// One event type a server offers. Untrusted: every string is bounded, and
/// the schemas are the server's native JSON-compatible values.
pub type Descriptor {
  Descriptor(
    name: String,
    description: String,
    delivery: List(String),
    input_schema: Dynamic,
    payload_schema: Dynamic,
  )
}

/// One event occurrence a poll returned.
pub type Occurrence {
  Occurrence(event_id: String, name: String, timestamp: String, data: Dynamic)
}

/// One poll result. `cursor` is the position to pass to the next poll, None
/// when the event type does not support replay.
pub type Batch {
  Batch(
    events: List(Occurrence),
    cursor: Option(String),
    truncated: Bool,
    has_more: Bool,
    next_poll_ms: Int,
  )
}

/// The settings object of an advertised Events extension, or why this server
/// cannot be asked for events. A modern server is required: the extension
/// relies on per-request capabilities, which older revisions do not have.
pub fn support(connection: client.Client) -> Result(Dynamic, client.Failure) {
  use <- bool.guard(
    when: !client.modern(connection),
    return: Error(client.Invalid(
      "the MCP server speaks a revision without extension negotiation",
    )),
  )
  case client.extension(connection, identifier) {
    Some(settings) ->
      case is_object(settings) {
        True -> Ok(settings)
        False ->
          Error(client.Invalid(
            "the MCP server's Events extension settings are not an object",
          ))
      }
    None ->
      Error(client.Invalid(
        "the MCP server does not advertise the Events extension",
      ))
  }
}

/// Whether this server can be asked for events.
pub fn supports(connection: client.Client) -> Bool {
  result.is_ok(support(connection))
}

/// Whether the server declared that its event types can change
/// (`extensions["io.modelcontextprotocol/events"].listChanged`).
pub fn list_changed(settings: Dynamic) -> Bool {
  decode.run(settings, decode.at(["listChanged"], decode.bool)) == Ok(True)
}

/// Every event type the server lists, with `nextCursor` followed for at most
/// `max_pages` pages and `max_descriptors` descriptors. `timeout` bounds the
/// whole listing, not each page, so a server that keeps paging cannot hold
/// the caller for many call timeouts. A descriptor whose `x-mcp-header`
/// annotations are invalid is left out, as the extension requires of a
/// Streamable HTTP client, and a descriptor that names no delivery mode is a
/// malformed answer.
pub fn list(
  connection: client.Client,
  timeout: Int,
) -> Result(List(Descriptor), client.Failure) {
  use _ <- result.try(support(connection))
  pages(connection, deadline(timeout), None, [], 0, 0)
}

/// The last monotonic instant a whole operation may run until. The budget
/// goes through the clock's scale so a test that speeds timers up speeds this
/// up too.
fn deadline(timeout: Int) -> Int {
  albedo_clock.monotonic_ms() + albedo_clock.delay_ms(int.max(timeout, 0))
}

/// What is left of the deadline, in the real milliseconds the client's own
/// waits are scaled from by `albedo_clock.delay_ms`.
fn remaining(until: Int) -> Result(Int, client.Failure) {
  let left = until - albedo_clock.monotonic_ms()
  case left > 0 {
    True -> Ok(left * int.max(albedo_clock.scale(), 1))
    False -> Error(client.Timeout)
  }
}

fn pages(
  connection: client.Client,
  until: Int,
  cursor: Option(String),
  collected: List(Descriptor),
  page_count: Int,
  bytes: Int,
) -> Result(List(Descriptor), client.Failure) {
  let params = case cursor {
    None -> "{}"
    Some(cursor) ->
      json.object([#("cursor", json.string(cursor))]) |> json.to_string
  }
  use left <- result.try(remaining(until))
  // Every events request declares that the client understands the extension.
  use answer <- result.try(client.request_with_extensions(
    connection,
    "events/list",
    params,
    [],
    [identifier],
    left,
  ))
  // The whole listing, pages included, may keep at most 256 KiB of answers.
  let bytes = bytes + encoded_size(answer)
  use _ <- result.try(case bytes <= max_response_bytes {
    True -> Ok(Nil)
    False ->
      Error(client.Invalid("events/list answered with more than 256 KiB"))
  })
  use page <- result.try(decoded_list(answer))
  let collected = list.append(collected, page.0)
  case list.length(collected) > max_descriptors {
    True ->
      Error(client.Invalid("events/list listed more than 256 event types"))
    False ->
      case page.1 {
        None -> unique(collected)
        Some(_) if page_count + 1 >= max_pages ->
          Error(client.Invalid("events/list paginated past 16 pages"))
        Some(next) ->
          pages(connection, until, Some(next), collected, page_count + 1, bytes)
      }
  }
}

/// A listed name identifies one event type: a repeated one would make its
/// `x-mcp-header` binding ambiguous.
fn unique(
  descriptors: List(Descriptor),
) -> Result(List(Descriptor), client.Failure) {
  use <- bool.guard(
    when: unique_names(descriptors, set.new()),
    return: Ok(descriptors),
  )
  Error(client.Invalid("events/list listed an event type twice"))
}

fn unique_names(descriptors: List(Descriptor), seen: Set(String)) -> Bool {
  case descriptors {
    [] -> True
    [descriptor, ..rest] ->
      case set.contains(seen, descriptor.name) {
        True -> False
        False -> unique_names(rest, set.insert(seen, descriptor.name))
      }
  }
}

/// One page: its descriptors and the cursor for the next page.
fn decoded_list(
  answer: Dynamic,
) -> Result(#(List(Descriptor), Option(String)), client.Failure) {
  use _ <- result.try(complete("events/list", answer))
  let decoder = {
    use events <- decode.field("events", decode.list(decode.dynamic))
    use next <- decode.optional_field(
      "nextCursor",
      None,
      decode.optional(decode.string),
    )
    decode.success(#(events, next))
  }
  use page <- result.try(
    decode.run(answer, decoder)
    |> result.replace_error(client.Invalid("events/list returned no events")),
  )
  use next <- result.try(case page.1 {
    None -> Ok(None)
    Some(cursor) -> cursor_value("events/list nextCursor", cursor)
  })
  use descriptors <- result.try(fold_descriptors(page.0, []))
  Ok(#(descriptors, next))
}

/// The result must be a standard `Result` that says it is complete; a
/// partial or input-required result is not an answer this client can use.
fn complete(method: String, answer: Dynamic) -> Result(Nil, client.Failure) {
  case decode.run(answer, decode.at(["resultType"], decode.string)) {
    Ok("complete") -> Ok(Nil)
    Ok(other) -> Error(client.Invalid(method <> " was not complete: " <> other))
    Error(_) ->
      Error(client.Invalid(method <> " did not say resultType complete"))
  }
}

/// Public so descriptor policy and truncation can be checked without a
/// connection.
pub fn decode_descriptor(
  value: Dynamic,
) -> Result(Option(Descriptor), client.Failure) {
  descriptor(value)
}

/// A descriptor with the poll wire's needs: a bounded name, a bounded
/// description, at least one of the three delivery modes, and annotations a
/// poll can mirror. A descriptor whose `x-mcp-header` annotations are invalid
/// is left out with a warning, as the extension asks of a Streamable HTTP
/// client; a name or delivery list that cannot name an event type is a
/// malformed answer.
fn descriptor(value: Dynamic) -> Result(Option(Descriptor), client.Failure) {
  let decoder = {
    use name <- decode.field("name", decode.string)
    use description <- decode.optional_field("description", "", decode.string)
    use delivery <- decode.field("delivery", decode.list(decode.string))
    use input <- decode.field("inputSchema", decode.dynamic)
    use payload <- decode.field("payloadSchema", decode.dynamic)
    decode.success(#(name, description, delivery, input, payload))
  }
  case decode.run(value, decoder) {
    Error(_) ->
      Error(client.Invalid("events/list returned a malformed event type"))
    Ok(#(name, description, delivery, input, payload)) -> {
      use _ <- result.try(
        case name != "" && string.code_unit_size(name) <= max_name_bytes {
          True -> Ok(Nil)
          False ->
            Error(client.Invalid("events/list returned an unusable event name"))
        },
      )
      use _ <- result.try(case is_schema(input) && is_schema(payload) {
        True -> Ok(Nil)
        False ->
          Error(client.Invalid(
            "events/list returned an event type whose schemas are not objects or booleans",
          ))
      })
      use modes <- result.try(modes(delivery))
      case param_headers.parse(input) {
        Error(Nil) -> {
          log.warning(
            "MCP Events: event type "
            <> name
            <> " has an invalid x-mcp-header and is left out",
          )
          Ok(None)
        }
        Ok(_) ->
          Ok(
            Some(Descriptor(
              name:,
              description: scalars.take_bytes(
                description,
                max_description_bytes,
              ),
              delivery: modes,
              input_schema: input,
              payload_schema: payload,
            )),
          )
      }
    }
  }
}

/// The delivery modes a descriptor offers, which the extension defines as a
/// non-empty subset of `poll`, `push` and `webhook`. An unknown or repeated
/// mode is a malformed descriptor, not one to quietly narrow.
fn modes(delivery: List(String)) -> Result(List(String), client.Failure) {
  let known =
    list.all(delivery, fn(mode) {
      list.contains([poll_mode, "push", "webhook"], mode)
    })
  case delivery, known && list.unique(delivery) == delivery {
    [], _ ->
      Error(client.Invalid(
        "events/list returned an event type with no delivery mode",
      ))
    _, True -> Ok(delivery)
    _, False ->
      Error(client.Invalid(
        "events/list returned an event type with an unusable delivery list",
      ))
  }
}

/// Whether a descriptor can be polled at all.
pub fn pollable(descriptor: Descriptor) -> Bool {
  list.contains(descriptor.delivery, poll_mode)
}

/// How a subscription's occurrences arrive.
pub type Delivery {
  /// One held `events/stream` delivers each occurrence as it happens.
  Push
  /// `events/poll` asks again at the interval the server recommends.
  Poll
}

/// The mode a subscription to `descriptor` uses: push when the server lists
/// it, because a held stream delivers as occurrences happen, else poll.
/// Error when it lists neither, as a webhook-only type does.
pub fn delivery(descriptor: Descriptor) -> Result(Delivery, Nil) {
  case list.contains(descriptor.delivery, push_mode), pollable(descriptor) {
    True, _ -> Ok(Push)
    False, True -> Ok(Poll)
    False, False -> Error(Nil)
  }
}

pub fn delivery_name(delivery: Delivery) -> String {
  case delivery {
    Push -> push_mode
    Poll -> poll_mode
  }
}

/// The params one subscription's `events/poll` or `events/stream` carries,
/// and the headers its arguments mirror. A descriptor that does not offer
/// `mode`, or whose arguments do not fit its `inputSchema`'s mirrored
/// headers, is refused before anything is sent.
fn subscription(
  connection: client.Client,
  descriptor: Descriptor,
  mode: String,
  arguments: Dynamic,
  cursor: Option(String),
  max_age_ms: Option(Int),
) -> Result(
  #(List(#(String, json.Json)), List(#(String, String))),
  client.Failure,
) {
  use _ <- result.try(support(connection))
  use _ <- result.try(
    case
      list.contains(descriptor.delivery, mode)
      && string.code_unit_size(descriptor.name) <= max_name_bytes
    {
      True -> Ok(Nil)
      False ->
        Error(client.Invalid(
          "the event type does not offer "
          <> mode
          <> " delivery: "
          <> descriptor.name,
        ))
    },
  )
  use headers <- result.try(case param_headers.parse(descriptor.input_schema) {
    Ok(headers) -> Ok(headers)
    Error(Nil) ->
      Error(client.Invalid(
        "the event type " <> descriptor.name <> " has an invalid x-mcp-header",
      ))
  })
  let headers = param_headers.values(headers, arguments)
  let arguments = case is_object(arguments) {
    True -> arguments
    False -> dynamic.properties([])
  }
  let fields = [
    #("name", json.string(descriptor.name)),
    #("arguments", encode(arguments)),
    #("cursor", case cursor {
      None -> json.null()
      Some(cursor) -> json.string(cursor)
    }),
  ]
  let fields = case max_age_ms {
    None -> fields
    Some(age) -> list.append(fields, [#("maxAgeMs", json.int(int.max(age, 0)))])
  }
  Ok(#(fields, headers))
}

/// One `events/poll` for `descriptor`: the first with `cursor` None
/// bootstraps the subscription, and each later one passes the cursor the
/// previous batch returned. `max_age_ms` bounds replay. A descriptor that
/// does not offer poll, or whose arguments do not fit its `inputSchema`'s
/// mirrored headers, is refused before the request is sent.
pub fn poll(
  connection: client.Client,
  descriptor: Descriptor,
  arguments: Dynamic,
  cursor: Option(String),
  max_age_ms: Option(Int),
  timeout: Int,
) -> Result(Batch, client.Failure) {
  use #(fields, headers) <- result.try(subscription(
    connection,
    descriptor,
    poll_mode,
    arguments,
    cursor,
    max_age_ms,
  ))
  let params =
    json.object(list.append(fields, [#("maxEvents", json.int(max_events))]))
    |> json.to_string
  use answer <- result.try(client.request_with_extensions(
    connection,
    "events/poll",
    params,
    headers,
    [identifier],
    timeout,
  ))
  use _ <- result.try(case encoded_size(answer) <= max_response_bytes {
    True -> Ok(Nil)
    False -> Error(client.Invalid("events/poll returned more than 256 KiB"))
  })
  use batch <- result.try(batch(answer))
  // A poll carries one subscription, so every occurrence must be its type.
  // A batch that mixes them is a malformed answer, not one to keep polling.
  case list.all(batch.events, fn(event) { event.name == descriptor.name }) {
    True -> Ok(batch)
    False ->
      Error(client.Invalid(
        "events/poll returned an occurrence of another event type",
      ))
  }
}

fn batch(answer: Dynamic) -> Result(Batch, client.Failure) {
  use _ <- result.try(complete("events/poll", answer))
  let decoder = {
    use events <- decode.field("events", decode.list(decode.dynamic))
    use cursor <- decode.optional_field(
      "cursor",
      None,
      decode.optional(decode.string),
    )
    use truncated <- decode.optional_field("truncated", False, decode.bool)
    use has_more <- decode.optional_field("hasMore", False, decode.bool)
    use next_poll_ms <- decode.optional_field(
      "nextPollMs",
      default_poll_ms,
      decode.int,
    )
    decode.success(#(events, cursor, truncated, has_more, next_poll_ms))
  }
  use page <- result.try(
    decode.run(answer, decoder)
    |> result.replace_error(client.Invalid("events/poll returned no events")),
  )
  use occurrences <- result.try(case list.length(page.0) > max_events {
    True -> Error(client.Invalid("events/poll returned more than 50 events"))
    False -> list.try_map(page.0, occurrence("events/poll", _))
  })
  use next <- result.try(case page.1 {
    None -> Ok(None)
    Some(cursor) -> cursor_value("events/poll cursor", cursor)
  })
  Ok(Batch(
    events: occurrences,
    cursor: next,
    truncated: page.2,
    has_more: page.3,
    next_poll_ms: int.max(page.4, 0),
  ))
}

/// One occurrence `method` returned: `eventId`, `name`, `timestamp` and
/// `data` are required, and `data` is an object, as the extension's
/// occurrence table says.
fn occurrence(
  method: String,
  value: Dynamic,
) -> Result(Occurrence, client.Failure) {
  let decoder = {
    use event_id <- decode.field("eventId", decode.string)
    use name <- decode.field("name", decode.string)
    use timestamp <- decode.field("timestamp", decode.string)
    use data <- decode.field("data", decode.dynamic)
    decode.success(#(event_id, name, timestamp, data))
  }
  case decode.run(value, decoder) {
    Error(_) ->
      Error(client.Invalid(method <> " returned a malformed occurrence"))
    Ok(#(event_id, name, timestamp, data)) -> {
      use _ <- result.try(
        case
          event_id != ""
          && string.code_unit_size(event_id) <= max_event_id_bytes
        {
          True -> Ok(Nil)
          False ->
            Error(client.Invalid(method <> " returned an unusable eventId"))
        },
      )
      use _ <- result.try(
        case name != "" && string.code_unit_size(name) <= max_name_bytes {
          True -> Ok(Nil)
          False ->
            Error(client.Invalid(method <> " returned an unusable event name"))
        },
      )
      use _ <- result.try(
        case
          timestamp != ""
          && string.code_unit_size(timestamp) <= max_timestamp_bytes
          && result.is_ok(albedo_clock.parse_rfc3339(timestamp))
        {
          True -> Ok(Nil)
          False ->
            Error(client.Invalid(method <> " returned an unusable timestamp"))
        },
      )
      use _ <- result.try(case is_object(data) {
        True -> Ok(Nil)
        False ->
          Error(client.Invalid(
            method <> " returned occurrence data that is not an object",
          ))
      })
      Ok(Occurrence(event_id:, name:, timestamp:, data:))
    }
  }
}

/// An open `events/stream` (push delivery) for event type `name`: the
/// request held on `connection`, the subject its messages arrive on, a
/// monitor that ends it with its connection's process, and the heartbeat
/// interval the server granted.
pub type Stream {
  Stream(
    connection: client.Client,
    id: Int,
    name: String,
    messages: Subject(client.Streamed),
    down: process.Monitor,
    heartbeat_ms: Int,
  )
}

/// What one message of an open stream says.
pub type Notice {
  /// `notifications/events/active`: delivery continues from `cursor`, after
  /// skipped history when `truncated`, with the heartbeat interval the
  /// server granted.
  Active(cursor: Option(String), truncated: Bool, heartbeat_ms: Int)
  /// `notifications/events/event`: one occurrence and the position after it.
  Occurred(event: Occurrence, cursor: Option(String))
  /// `notifications/events/heartbeat`: the position the server has checked
  /// up to.
  Heartbeat(cursor: Option(String))
  /// A message that moves nothing but shows the stream is alive:
  /// `notifications/events/error`, which the server retries by itself, or a
  /// notification this client does not know, ignored for forward
  /// compatibility.
  Alive
  /// The stream is over: Ok when the server closed it with its result, else
  /// why. `notifications/events/terminated` keeps the server's error.
  Over(Result(Nil, client.Failure))
}

/// Opens one `events/stream` for `descriptor` from `cursor` and waits up to
/// `timeout` for the `notifications/events/active` that confirms it. Returns
/// the open stream and that confirmation as a batch with no occurrences,
/// due again once the stream would count as dead. An error answer keeps the
/// server's code; a stream that says anything else first, or nothing in
/// time, is cancelled.
pub fn stream(
  connection: client.Client,
  descriptor: Descriptor,
  arguments: Dynamic,
  cursor: Option(String),
  max_age_ms: Option(Int),
  timeout: Int,
) -> Result(#(Stream, Batch), client.Failure) {
  use #(fields, headers) <- result.try(subscription(
    connection,
    descriptor,
    push_mode,
    arguments,
    cursor,
    max_age_ms,
  ))
  let messages = process.new_subject()
  let down = process.monitor(client.pid(connection))
  let held =
    client.hold(
      connection,
      "events/stream",
      json.object(fields) |> json.to_string,
      headers,
      [identifier],
      stream_intake,
      process.send(messages, _),
    )
  case held {
    Error(failure) -> {
      process.demonitor_process(down)
      Error(failure)
    }
    Ok(id) -> {
      let opened =
        Stream(
          connection,
          id,
          descriptor.name,
          messages,
          down,
          min_heartbeat_ms,
        )
      confirmed(opened, timeout)
    }
  }
}

/// Waits up to `timeout` for the `notifications/events/active` that confirms
/// `opened`, cancelling a stream that says anything else first.
fn confirmed(
  opened: Stream,
  timeout: Int,
) -> Result(#(Stream, Batch), client.Failure) {
  let first =
    receive(opened, albedo_clock.delay_ms(timeout))
    |> result.map(take(opened, _))
  case first {
    Ok(Active(cursor, truncated, heartbeat_ms)) -> {
      let batch = Batch([], cursor, truncated, False, quiet_ms(heartbeat_ms))
      Ok(#(Stream(..opened, heartbeat_ms:), batch))
    }
    Ok(Over(Error(failure))) -> {
      close(opened, "the stream failed before it was confirmed")
      Error(failure)
    }
    Ok(_) -> {
      close(opened, "the stream was not confirmed first")
      Error(client.Invalid(
        "events/stream did not start with notifications/events/active",
      ))
    }
    Error(Nil) -> {
      close(opened, "the stream was not confirmed in time")
      Error(client.Timeout)
    }
  }
}

/// How long a stream granted `heartbeat_ms` may stay silent before it counts
/// as dead: three intervals, as the extension's Lifecycle section says.
pub fn quiet_ms(heartbeat_ms: Int) -> Int {
  3 * heartbeat_ms
}

/// Cancels a stream and drops the messages it had already sent. A stream
/// that already ended is not cancelled again.
pub fn close(stream: Stream, reason: String) -> Nil {
  client.cancel_hold(stream.connection, stream.id, reason)
  discard(stream)
}

/// Drops a stream's undelivered messages and its monitor, once its
/// connection has closed or cancelled it and can send no more.
pub fn discard(stream: Stream) -> Nil {
  process.demonitor_process(stream.down)
  drain(stream.messages)
}

fn drain(messages: Subject(client.Streamed)) -> Nil {
  case process.receive(messages, 0) {
    Ok(_) -> drain(messages)
    Error(Nil) -> Nil
  }
}

/// Adds what `stream` sends to `selector`: its messages, and an end when its
/// connection's process goes away without saying so.
pub fn select(
  selector: process.Selector(a),
  stream: Stream,
  mapping: fn(client.Streamed) -> a,
) -> process.Selector(a) {
  selector
  |> process.select_map(stream.messages, mapping)
  |> process.select_specific_monitor(stream.down, fn(_) {
    mapping(held_requests.Ended(Error(client.Lost("the MCP connection ended"))))
  })
}

/// The next message `stream` sends, waiting up to `timeout` ms.
pub fn receive(stream: Stream, timeout: Int) -> Result(client.Streamed, Nil) {
  process.new_selector()
  |> select(stream, fn(message) { message })
  |> process.selector_receive(timeout)
}

/// What a message taken from `stream` says. Taking it makes room for
/// another, so the reader stays within `stream_intake`.
pub fn take(stream: Stream, message: client.Streamed) -> Notice {
  case message {
    held_requests.Notified(size:, ..) ->
      client.taken(stream.connection, stream.id, size)
    held_requests.Ended(_) -> Nil
  }
  notice(message, stream.name)
}

/// What one message of a stream for event type `name` says. Each is
/// untrusted: a malformed one ends the stream as an unusable answer, and so
/// does an occurrence of another type, since a stream carries one
/// subscription. The client bounded its size before it arrived.
pub fn notice(message: client.Streamed, name: String) -> Notice {
  case message {
    held_requests.Ended(Ok(_)) -> Over(Ok(Nil))
    held_requests.Ended(Error(failure)) -> Over(Error(failure))
    held_requests.Notified(method, params, _) -> notified(method, params, name)
  }
}

fn notified(method: String, params: Dynamic, name: String) -> Notice {
  let read = case method {
    "notifications/events/active" -> active(params)
    "notifications/events/event" -> pushed(params, name)
    "notifications/events/heartbeat" ->
      stream_cursor(params) |> result.map(Heartbeat)
    "notifications/events/error" -> recoverable(params)
    "notifications/events/terminated" -> terminated(params)
    _ -> Ok(Alive)
  }
  case read {
    Ok(notice) -> notice
    Error(failure) -> Over(Error(failure))
  }
}

fn active(params: Dynamic) -> Result(Notice, client.Failure) {
  let decoder = {
    use truncated <- decode.optional_field("truncated", False, decode.bool)
    use heartbeat_ms <- decode.field("heartbeatMs", decode.int)
    decode.success(#(truncated, heartbeat_ms))
  }
  use #(truncated, heartbeat_ms) <- result.try(
    decode.run(params, decoder)
    |> result.replace_error(client.Invalid(
      "events/stream sent a malformed notifications/events/active",
    )),
  )
  use cursor <- result.try(stream_cursor(params))
  case heartbeat_ms >= 1 {
    True ->
      Ok(Active(
        cursor,
        truncated,
        int.clamp(heartbeat_ms, min_heartbeat_ms, max_heartbeat_ms),
      ))
    False ->
      Error(client.Invalid("events/stream granted an unusable heartbeatMs"))
  }
}

fn pushed(params: Dynamic, name: String) -> Result(Notice, client.Failure) {
  use event <- result.try(occurrence("events/stream", params))
  use cursor <- result.try(stream_cursor(params))
  case event.name == name {
    True -> Ok(Occurred(event, cursor))
    False ->
      Error(client.Invalid(
        "events/stream sent an occurrence of another event type",
      ))
  }
}

/// The `cursor` a stream message carries; absent is the same as null.
fn stream_cursor(params: Dynamic) -> Result(Option(String), client.Failure) {
  let decoder =
    decode.optional_field(
      "cursor",
      None,
      decode.optional(decode.string),
      decode.success,
    )
  case decode.run(params, decoder) {
    Ok(None) -> Ok(None)
    Ok(Some(cursor)) -> cursor_value("events/stream cursor", cursor)
    Error(_) -> Error(client.Invalid("events/stream sent a malformed cursor"))
  }
}

/// A recoverable failure the server retries by itself. Its `error` is a
/// JSON-RPC error object, as on `terminated`.
fn recoverable(params: Dynamic) -> Result(Notice, client.Failure) {
  error_object(params, "notifications/events/error")
  |> result.replace(Alive)
}

fn terminated(params: Dynamic) -> Result(Notice, client.Failure) {
  error_object(params, "notifications/events/terminated")
  |> result.map(fn(failure) { Over(Error(failure)) })
}

/// The `error` object `method` carries, as the server's refusal.
fn error_object(
  params: Dynamic,
  method: String,
) -> Result(client.Failure, client.Failure) {
  let decoder = {
    use code <- decode.subfield(["error", "code"], decode.int)
    use message <- decode.subfield(["error", "message"], decode.string)
    decode.success(client.Rejected(code, message))
  }
  decode.run(params, decoder)
  |> result.replace_error(client.Invalid(
    "events/stream sent a malformed " <> method,
  ))
}

/// What a run of notices from one stream adds up to.
pub type Gathered {
  Gathered(
    /// The batch to settle, when a notice gave a position: occurrences in
    /// order, the last position given, and `truncated` when any `active`
    /// reported skipped history.
    batch: Option(Batch),
    /// The heartbeat interval the last `active` granted.
    heartbeat_ms: Int,
    /// How the stream ended, when it did.
    over: Option(Result(Nil, client.Failure)),
  )
}

/// Folds `notices`, oldest first, from a stream granted `heartbeat_ms` into
/// what they add up to. A notice after the one that ends the stream is
/// ignored.
pub fn gather(heartbeat_ms: Int, notices: List(Notice)) -> Gathered {
  let start = Gathered(None, heartbeat_ms, None)
  let gathered =
    list.fold(notices, start, fn(gathered, notice) {
      case gathered.over {
        Some(_) -> gathered
        None -> gathered_with(gathered, notice)
      }
    })
  let batch =
    option.map(gathered.batch, fn(batch) {
      Batch(
        ..batch,
        events: list.reverse(batch.events),
        next_poll_ms: quiet_ms(gathered.heartbeat_ms),
      )
    })
  Gathered(..gathered, batch:)
}

/// One notice added to a gathered run, whose occurrences are kept newest
/// first until `gather` reverses them.
fn gathered_with(gathered: Gathered, notice: Notice) -> Gathered {
  let moved = fn(cursor, events, truncated) {
    let before = option.unwrap(gathered.batch, Batch([], None, False, False, 0))
    Some(
      Batch(
        ..before,
        events: list.append(events, before.events),
        cursor:,
        truncated: before.truncated || truncated,
      ),
    )
  }
  case notice {
    Active(cursor, truncated, heartbeat_ms) ->
      Gathered(..gathered, batch: moved(cursor, [], truncated), heartbeat_ms:)
    Occurred(event, cursor) ->
      Gathered(..gathered, batch: moved(cursor, [event], False))
    Heartbeat(cursor) -> Gathered(..gathered, batch: moved(cursor, [], False))
    Alive -> gathered
    Over(end) -> Gathered(..gathered, over: Some(end))
  }
}

/// What a failure says, for a caller that turns it into a tool or RPC error.
/// A server-reported rejection keeps its code and message.
pub fn failure_text(failure: client.Failure) -> String {
  case failure {
    client.Rejected(code, message) ->
      "the MCP server refused the request ("
      <> int.to_string(code)
      <> "): "
      <> message
    client.Invalid(reason) -> "the MCP server answered unusably: " <> reason
    client.Timeout -> "the MCP server did not answer in time"
    client.Lost(reason) -> "the MCP connection was lost: " <> reason
    client.Unauthorized(reason) ->
      "the MCP server requires a sign-in: " <> reason
  }
}

/// JSON Schema permits object schemas and the boolean accept/refuse schemas.
fn is_schema(value: Dynamic) -> Bool {
  is_object(value) || result.is_ok(decode.run(value, decode.bool))
}

fn is_object(value: Dynamic) -> Bool {
  decode.run(value, decode.dict(decode.string, decode.dynamic)) |> result.is_ok
}

fn encode(value: Dynamic) -> json.Json {
  albedo_model.encode_value(value)
}

fn encoded_size(value: Dynamic) -> Int {
  encode(value) |> json.to_string |> string.code_unit_size
}

/// A cursor the client may pass back. An empty or oversized one is refused
/// rather than dropped: None would silently restart from now.
fn cursor_value(
  what: String,
  cursor: String,
) -> Result(Option(String), client.Failure) {
  use <- bool.guard(
    when: cursor != "" && string.code_unit_size(cursor) <= max_cursor_bytes,
    return: Ok(Some(cursor)),
  )
  Error(client.Invalid("the MCP server answered with an unusable " <> what))
}

/// Each page's descriptors, keeping the ones the server listed and dropping
/// one whose annotations a poll could not mirror.
fn fold_descriptors(
  values: List(Dynamic),
  collected: List(Descriptor),
) -> Result(List(Descriptor), client.Failure) {
  case values {
    [] -> Ok(collected)
    [value, ..rest] ->
      case descriptor(value) {
        Ok(Some(found)) -> fold_descriptors(rest, [found, ..collected])
        Ok(None) -> fold_descriptors(rest, collected)
        Error(failure) -> Error(failure)
      }
  }
}
