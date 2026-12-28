//// Honcho's v3 REST protocol. Each message has an Albedo source key in its
//// metadata. A successful lookup can reconcile a lost write receipt; an
//// empty lookup alone cannot prove an earlier request never committed.

import albedo_bytes/scalars
import albedo_clock
import albedo_ext_honcho/config.{type Destination}
import albedo_ext_honcho/generated/v3/unreferenced as copy
import albedo_ext_honcho/generated/v3/v3 as wire
import albedo_http
import albedo_sdk/network
import albedo_sdk/network_context
import gleam/bit_array
import gleam/bool
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Failure {
  Retry(String)
  Refused(String)
  Unknown(String)
  Absent(String)
}

pub fn describe(error: Failure) -> String {
  case error {
    Retry(reason) | Refused(reason) | Unknown(reason) | Absent(reason) -> reason
  }
}

type Request {
  Query(check: fn() -> Result(Nil, String))
  CreateMessage(claim: fn() -> Result(Nil, String))
}

type Budget {
  Budget(total_ms: Int, header_ms: Int)
}

const connect_ms = 3000

const normal = Budget(total_ms: 10_000, header_ms: connect_ms)

fn failed(request: Request, reason: String) -> Failure {
  case request {
    Query(_) -> Retry(reason)
    CreateMessage(_) -> Unknown(reason)
  }
}

fn post(
  dest: Destination,
  path: String,
  body: json.Json,
  decoder: decode.Decoder(a),
  request: Request,
  budget: Budget,
) -> Result(a, Failure) {
  use key <- result.try(config.api_key(dest) |> result.map_error(Refused))
  let deadline = albedo_clock.monotonic_ms() + budget.total_ms
  use conn <- result.try(open_connection(dest, path, key, body, request, budget))
  use <- albedo_http.with_connection_discard_errors(conn)
  use head <- result.try(receive_headers(conn, deadline, request))
  decode_response(conn, deadline, head, decoder, request)
}

fn open_connection(
  dest: Destination,
  path: String,
  key: String,
  body: json.Json,
  request: Request,
  budget: Budget,
) -> Result(albedo_http.Connection, Failure) {
  use route <- result.try(
    network.resolve(network.Extension("honcho")) |> result.map_error(Refused),
  )
  let guard = case request {
    CreateMessage(claim) | Query(claim) -> Some(fn(_) { claim() })
  }
  albedo_http.open_once_with_timeouts(
    albedo_http.Options(..network_context.connection_options(), route:, guard:),
    dest.endpoint <> "/v3/workspaces" <> path,
    [
      #("authorization", "Bearer " <> key),
      #("accept", "application/json"),
      #("content-type", "application/json"),
    ],
    json.to_string_tree(body),
    connect_ms: int.min(budget.total_ms, connect_ms),
    header_ms: budget.header_ms,
  )
  |> result.map_error(fn(error) {
    case error {
      albedo_http.RequestRefused(reason) -> Refused(reason)
      albedo_http.TimedOut ->
        failed(request, "Honcho request timed out during connection setup")
      _ -> failed(request, "Honcho request did not complete")
    }
  })
}

fn receive_headers(
  conn: albedo_http.Connection,
  deadline: Int,
  request: Request,
) -> Result(albedo_http.Message, Failure) {
  albedo_http.receive_until(conn, deadline)
  |> result.map_error(fn(error) {
    case error {
      albedo_http.TimedOut ->
        failed(request, "Timed out waiting for Honcho response headers")
      _ -> failed(request, "Missing Honcho response")
    }
  })
}

fn decode_response(
  conn: albedo_http.Connection,
  deadline: Int,
  head: albedo_http.Message,
  decoder: decode.Decoder(a),
  request: Request,
) -> Result(a, Failure) {
  case head {
    albedo_http.Headers(code, _, final) if code >= 200 && code < 300 ->
      decode_success_body(conn, deadline, final, decoder, request)
    albedo_http.Headers(code, _, _) -> Error(http_status_failure(request, code))
    _ -> Error(failed(request, "Missing Honcho response headers"))
  }
}

fn decode_success_body(
  conn: albedo_http.Connection,
  deadline: Int,
  final: Bool,
  decoder: decode.Decoder(a),
  request: Request,
) -> Result(a, Failure) {
  use bytes <- result.try(
    case final {
      True -> Ok(<<>>)
      False -> read_body(conn, deadline, 1_048_576, [])
    }
    |> result.map_error(failed(request, _)),
  )
  use text <- result.try(
    bit_array.to_string(bytes)
    |> result.replace_error(failed(request, "Invalid Honcho response encoding")),
  )
  json.parse(text, decoder)
  |> result.replace_error(failed(request, "Unexpected Honcho response format"))
}

fn http_status_failure(request: Request, code: Int) -> Failure {
  let status = "Honcho returned HTTP " <> int.to_string(code)
  case code {
    404 -> Absent(status)
    429 -> Retry(status)
    408 | 425 -> failed(request, status)
    code if code >= 500 -> failed(request, status)
    _ -> Refused(status)
  }
}

fn read_body(
  conn: albedo_http.Connection,
  deadline: Int,
  remaining: Int,
  chunks: List(BitArray),
) -> Result(BitArray, String) {
  case albedo_http.receive_until(conn, deadline) {
    Ok(albedo_http.Data(bytes, final)) -> {
      let left = remaining - bit_array.byte_size(bytes)
      case left, final {
        n, _ if n < 0 -> Error("Oversized Honcho response")
        _, True -> Ok(bit_array.concat(list.reverse([bytes, ..chunks])))
        _, False -> read_body(conn, deadline, left, [bytes, ..chunks])
      }
    }
    Error(albedo_http.TimedOut) ->
      Error("Timed out reading Honcho response body")
    _ -> Error("Incomplete Honcho response")
  }
}

fn workspace(dest: Destination) -> String {
  "/" <> dest.workspace
}

fn session(dest: Destination, id: String) -> String {
  workspace(dest) <> "/sessions/" <> id
}

fn human(dest: Destination) -> String {
  workspace(dest) <> "/peers/" <> dest.human
}

fn id_body(id: String) -> json.Json {
  wire.encode_identity_request(wire.IdentityRequest(id))
}

fn identity(
  dest: Destination,
  path: String,
  body: json.Json,
  id: String,
  check: fn() -> Result(Nil, String),
) -> Result(Nil, Failure) {
  use got <- result.try(post(
    dest,
    path,
    body,
    wire.identity_decoder(),
    Query(check),
    normal,
  ))
  case got.id == id {
    True -> Ok(Nil)
    False -> Error(Refused("Honcho returned a different resource ID"))
  }
}

pub fn ensure(
  dest: Destination,
  remote_session: String,
  check: fn() -> Result(Nil, String),
) -> Result(Nil, Failure) {
  use <- bool.guard(
    when: !config.valid_id(remote_session),
    return: Error(Refused("Invalid Honcho session ID")),
  )
  use _ <- result.try(identity(
    dest,
    "",
    id_body(dest.workspace),
    dest.workspace,
    check,
  ))
  let peers = workspace(dest) <> "/peers"
  use _ <- result.try(identity(
    dest,
    peers,
    id_body(dest.human),
    dest.human,
    check,
  ))
  use _ <- result.try(identity(
    dest,
    peers,
    id_body(dest.assistant),
    dest.assistant,
    check,
  ))
  // Queued and backfilled messages keep their original timestamps.
  let membership = fn(observe) {
    wire.encode_membership(wire.Membership(observe, "1970-01-01T00:00:00Z"))
  }
  let members =
    json.object([
      #(dest.human, membership(True)),
      #(dest.assistant, membership(False)),
    ])
  identity(
    dest,
    workspace(dest) <> "/sessions",
    wire.encode_session_request(wire.SessionRequest(remote_session, members)),
    remote_session,
    check,
  )
}

pub fn representation(
  dest: Destination,
  query: String,
  check: fn() -> Result(Nil, String),
) -> Result(String, Failure) {
  let body =
    wire.encode_representation_request(wire.RepresentationRequest(
      scalars.take(query, 10_000),
      8,
    ))
  post(
    dest,
    human(dest) <> "/representation",
    body,
    wire.representation_decoder(),
    Query(check),
    Budget(total_ms: 1500, header_ms: 1500),
  )
  |> result.map(fn(reply) { scalars.take(reply.representation, 4000) })
}

pub fn chat(
  dest: Destination,
  remote_session: String,
  query: String,
  check: fn() -> Result(Nil, String),
) -> Result(String, Failure) {
  use <- bool.guard(
    !config.valid_id(remote_session),
    Error(Refused("Invalid Honcho session ID")),
  )
  case string.trim(query) == "" || scalars.length(query) > 10_000 {
    True ->
      Error(Refused("Honcho chat requires a query of 1 to 10000 characters"))
    False -> {
      let body =
        wire.encode_chat_request(wire.ChatRequest(query, remote_session))
      post(
        dest,
        human(dest) <> "/chat",
        body,
        wire.chat_answer_decoder(),
        Query(check),
        Budget(total_ms: 60_000, header_ms: 60_000),
      )
      |> result.map(fn(reply) { scalars.take(reply.content, 16_000) })
    }
  }
}

fn lookup(
  dest: Destination,
  remote: String,
  key: String,
  decoder: decode.Decoder(a),
  check: fn() -> Result(Nil, String),
) -> Result(a, Failure) {
  post(
    dest,
    session(dest, remote) <> "/messages/list?size=2",
    wire.encode_message_lookup(
      wire.MessageLookup(wire.MessageLookupFilters(wire.SourceKey(key))),
    ),
    decoder,
    Query(check),
    normal,
  )
}

pub fn find(
  dest: Destination,
  remote_session: String,
  source_key: String,
  check: fn() -> Result(Nil, String),
) -> Result(Option(String), Failure) {
  use matches <- result.try(lookup(
    dest,
    remote_session,
    source_key,
    wire.receipt_page_decoder(),
    check,
  ))
  case matches.items {
    [] -> Ok(None)
    [receipt]
      if receipt.metadata.albedo_source == source_key && receipt.id != ""
    -> Ok(Some(receipt.id))
    _ -> Error(Refused("Honcho returned conflicting source receipts"))
  }
}

/// Read exactly the acknowledged part, including edits the remote retained.
pub fn copy_part(
  dest: Destination,
  remote: String,
  key: String,
  id: String,
  check: fn() -> Result(Nil, String),
) -> Result(#(String, String, Option(String)), Failure) {
  use matches <- result.try(lookup(
    dest,
    remote,
    key,
    copy.copy_page_decoder(),
    check,
  ))
  case matches.items {
    [message]
      if message.id == id
      && message.metadata.albedo_source == key
      && { message.peer_id == dest.human || message.peer_id == dest.assistant }
    -> Ok(#(message.peer_id, message.content, Some(message.created_at)))
    [] -> Error(Retry("Honcho has not returned the fork source receipt yet"))
    _ -> Error(Refused("Honcho fork source message does not match its receipt"))
  }
}

pub fn create(
  dest: Destination,
  remote_session: String,
  peer: String,
  source_key: String,
  content: String,
  timestamp: Option(String),
  copied: Bool,
  claim: fn() -> Result(Nil, String),
) -> Result(String, Failure) {
  let configuration = case copied {
    True -> Some(wire.MessageConfiguration(wire.Reasoning(False)))
    False -> None
  }
  let message =
    wire.MessageRequest(
      created_at: timestamp,
      configuration:,
      peer_id: peer,
      content:,
      metadata: wire.SourceKey(source_key),
    )
  use receipts <- result.try(post(
    dest,
    session(dest, remote_session) <> "/messages",
    wire.encode_message_batch(wire.MessageBatch([message])),
    wire.receipts_decoder(),
    CreateMessage(claim),
    normal,
  ))
  case receipts {
    [receipt]
      if receipt.metadata.albedo_source == source_key && receipt.id != ""
    -> Ok(receipt.id)
    _ -> Error(Unknown("Honcho did not acknowledge the submitted source"))
  }
}
