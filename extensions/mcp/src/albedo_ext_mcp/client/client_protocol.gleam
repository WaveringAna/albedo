//// Pure MCP client protocol framing, version negotiation decoding,
//// capability inspection, HTTP header/auth helpers, and byte-channel line
//// buffering used by `albedo_ext_mcp/client`.

import albedo_ext_mcp/protocol/http
import albedo_ext_mcp/protocol/jsonrpc.{type Incoming, type Rejection}
import albedo_ports
import albedo_ports/subprocess
import albedo_ports/unix_socket
import albedo_sdk/mcp_check.{type Kind}
import gleam/bit_array
import gleam/bool
import gleam/bytes_tree.{type BytesTree}
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/port.{type Port}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree.{type StringTree}

pub const newest_modern_version = "2026-07-28"

/// Revisions without a handshake, newest first: each request carries its
/// version and the client's capabilities in `_meta`.
const modern_versions = [newest_modern_version]

const offered_legacy_version = "2025-11-25"

/// Revisions opened with `initialize`, newest first; the first is offered.
const legacy = [offered_legacy_version, "2025-06-18", "2025-03-26", "2024-11-05"]

/// The Events extension's identifier (extension negotiation, 2026-07-28
/// basic/versioning). A server advertising it under `capabilities.extensions`
/// may be sent `events/*`; a client declares it per request to say it
/// understands them.
pub const events_extension = "io.modelcontextprotocol/events"

/// The Skills extension's identifier (SEP-2640). A server advertising it
/// under `capabilities.extensions` serves Agent Skills through `skills/list`,
/// `skills/get` and `resources/read`. The client declares it in `initialize`
/// and on each `skills/*` request, since SEP-2133 negotiates extensions in
/// both eras.
pub const skills_extension = "io.modelcontextprotocol/skills"

/// Lines longer than this arrive in pieces the client joins, over a port or
/// a socket.
pub const line_bytes = 1_048_576

/// The `_meta` key that holds the `Identity`.
const session_meta_key = "sh.albedo/session"

/// The albedo session a client works for, which every message it sends names
/// in `_meta` so a session-aware server can tell sessions apart.
pub type Identity {
  Identity(id: String, name: String)
}

/// The protocol a server was found to speak.
pub type Era {
  /// A 2026-07-28 or later server: no session, `_meta` on every request.
  Modern(version: String)
  /// A server that `initialize` opened at this version.
  Legacy(version: String)
}

/// What one byte channel reported: the stdio server's port, or the socket a
/// socket server answers on.
pub type Channel {
  /// A frame's bytes, without the newline, and whether a newline ended it
  /// rather than the channel's buffer.
  Line(bytes: BitArray, complete: Bool)
  /// The stdio server's program exited with `status`.
  Exited(status: Int)
  /// The socket's peer closed it, or the connection failed.
  Closed
  Other
}

/// The bytes of a frame still arriving over a byte channel, and how many so
/// far, which the line cap is checked against.
pub type Frames {
  Frames(bytes: BytesTree, size: Int)
}

/// Result of appending one chunk to the arriving byte-channel frame.
pub type LineStep {
  Partial(frames: Frames)
  /// `size` is the frame's, in bytes.
  Complete(frames: Frames, messages: List(Incoming), size: Int)
}

/// Next step after receiving the answer to `server/discover`.
pub type DiscoverAction {
  ReadyModern(version: String, opened: Dynamic)
  /// A modern server refused the probed version and lists `version`.
  RetryModern(version: String)
  FallbackHandshake
  DiscoverFailed(reason: String)
  /// The server speaks no protocol version albedo speaks; `reason` names
  /// the versions it lists.
  Incompatible(reason: String)
}

/// Next step after an HTTP server-sent stream ends.
pub type ListenDecision {
  StopListening
  Reconnect(last_event: String, failures: Int, wait_ms: Int)
  StreamSessionEnded
}

/// Next step after an HTTP worker's POST ends.
pub type PostDecision {
  /// The server ended the session.
  PostSessionGone
  /// The POST carried no request: the announcement, if one waits on it.
  PostAnnounced
  /// The `server/discover` probe `id` got no modern answer: `initialize`.
  PostFallback(id: Int)
  /// The POST ended without the response to `id`, for `reason`, a failure
  /// of `kind`.
  PostFailed(id: Int, reason: String, kind: Kind)
  PostTimedOut(id: Int)
}

/// The stream a server that just opened sends its own messages on.
pub type OwnStream {
  /// None, or the one byte channel the server already answers on.
  NoStream
  /// A modern server's `subscriptions/listen` for its list changes.
  ListChanges
  /// A 2025-11-25 HTTP session's GET stream.
  SessionStream
}

/// Result of decoding one paginated list response.
pub type PageStep {
  PageDone(items: List(Dynamic))
  PageMore(items: List(Dynamic), next: Option(String))
  PageInvalid(reason: String)
}

pub fn declared(opened: Dynamic) -> Dynamic {
  decode.run(opened, decode.at(["capabilities"], decode.dynamic))
  |> result.unwrap(dynamic.properties([]))
}

/// Whether a `capabilities` object declares the channel capability, which
/// the contract spells as an object under its name.
pub fn declares_channel(capabilities: Dynamic) -> Bool {
  decode.run(
    capabilities,
    decode.at(
      ["experimental", "claude/channel"],
      decode.dict(decode.string, decode.dynamic),
    ),
  )
  |> result.is_ok
}

/// What the server says about itself when it opens: its `instructions`, else
/// its `serverInfo` description or title, else "". Untrusted and unbounded.
pub fn description(opened: Dynamic) -> String {
  [["instructions"], ["serverInfo", "description"], ["serverInfo", "title"]]
  |> list.find_map(fn(path) {
    case decode.run(opened, decode.at(path, decode.string)) {
      Ok(text) if text != "" -> Ok(text)
      _ -> Error(Nil)
    }
  })
  |> result.unwrap("")
}

pub fn page_params(cursor: Option(String)) -> String {
  case cursor {
    None -> "{}"
    Some(cursor) ->
      json.to_string(json.object([#("cursor", json.string(cursor))]))
  }
}

pub fn decode_page(
  method: String,
  key: String,
  page: Dynamic,
  left: Int,
  max_pages: Int,
) -> PageStep {
  let decoder = {
    use items <- decode.field(key, decode.list(decode.dynamic))
    use next <- decode.optional_field(
      "nextCursor",
      None,
      decode.optional(decode.string),
    )
    decode.success(#(items, next))
  }
  case decode.run(page, decoder) {
    Error(_) -> PageInvalid(method <> " returned no " <> key)
    Ok(#(items, None)) -> PageDone(items)
    Ok(#(_, Some(_))) if left <= 1 ->
      PageInvalid(method <> " paginated past " <> int.to_string(max_pages))
    Ok(#(items, next)) -> PageMore(items, next)
  }
}

/// A request's params and the HTTP headers its revision asks for. A `token`
/// asks for progress under it (2026-07-28 basic/patterns/progress).
pub fn framed(
  era: Option(Era),
  method: String,
  params: String,
  parameters: List(#(String, String)),
  extensions: List(String),
  session: Option(Identity),
  token: Option(Int),
) -> #(String, List(#(String, String))) {
  case era {
    None | Some(Legacy(_)) -> #(with_session(params, session, token), [])
    Some(Modern(version)) -> {
      let headers = [
        #("mcp-protocol-version", version),
        #("mcp-method", method),
        ..list.map(parameters, fn(header) {
          #(header.0, header_value(header.1))
        })
      ]
      let headers = case named(method, params) {
        Some(name) -> [#("mcp-name", header_value(name)), ..headers]
        None -> headers
      }
      let meta = meta(version, extensions, session, token)
      #(jsonrpc.with_meta(params, meta), headers)
    }
  }
}

/// The per-request `_meta` of the 2026-07-28 revision (basic/index, "_meta").
/// Each extension in `extensions` is declared with empty settings, which says
/// the client understands it, and a `token` asks for progress.
fn meta(
  version: String,
  extensions: List(String),
  session: Option(Identity),
  token: Option(Int),
) -> json.Json {
  let capabilities = case extensions {
    [] -> json.object([])
    _ ->
      json.object([
        #(
          "extensions",
          json.object(
            list.map(extensions, fn(identifier) {
              #(identifier, json.object([]))
            }),
          ),
        ),
      ])
  }
  json.object([
    #("io.modelcontextprotocol/protocolVersion", json.string(version)),
    #(
      "io.modelcontextprotocol/clientInfo",
      json.object([
        #("name", json.string("albedo")),
        #("version", json.string("1")),
      ]),
    ),
    #("io.modelcontextprotocol/clientCapabilities", capabilities),
    ..list.append(session_entries(session), token_entries(token))
  ])
}

/// The `_meta` member asking for progress under `token`, none without one.
fn token_entries(token: Option(Int)) -> List(#(String, json.Json)) {
  case token {
    None -> []
    Some(token) -> [#("progressToken", json.int(token))]
  }
}

/// The `_meta` member naming the session, none for a client with no session.
fn session_entries(session: Option(Identity)) -> List(#(String, json.Json)) {
  case session {
    None -> []
    Some(Identity(id, name)) -> [
      #(
        session_meta_key,
        json.object([#("id", json.string(id)), #("name", json.string(name))]),
      ),
    ]
  }
}

/// Notification `params` fields with the session's `_meta` added when there is
/// one.
pub fn notification_params(
  fields: List(#(String, json.Json)),
  session: Option(Identity),
) -> json.Json {
  case session_entries(session) {
    [] -> json.object(fields)
    entries -> json.object([#("_meta", json.object(entries)), ..fields])
  }
}

/// An empty result, carrying the session's `_meta` when there is one.
pub fn result_meta(session: Option(Identity)) -> json.Json {
  notification_params([], session)
}

/// `params` (a JSON object's text) with the session's `_meta` added, and a
/// progress `token`.
fn with_session(
  params: String,
  session: Option(Identity),
  token: Option(Int),
) -> String {
  case list.append(session_entries(session), token_entries(token)) {
    [] -> params
    entries -> jsonrpc.with_meta(params, json.object(entries))
  }
}

/// What `Mcp-Name` carries: the tool, prompt, or event type name, or the
/// resource URI. `events/poll` and `events/stream` name the event type they
/// subscribe to.
fn named(method: String, params: String) -> Option(String) {
  let key = case method {
    "tools/call" | "prompts/get" | "events/poll" | "events/stream" -> Ok("name")
    "resources/read" -> Ok("uri")
    _ -> Error(Nil)
  }
  case key {
    Error(Nil) -> None
    Ok(key) ->
      json.parse(params, decode.at([key], decode.string)) |> option.from_result
  }
}

/// A header value as the 2026-07-28 Streamable HTTP "Value Encoding" asks:
/// as is when it is plain visible ASCII, else base64 between the sentinels.
fn header_value(value: String) -> String {
  let plain =
    list.all(string.to_utf_codepoints(value), fn(point) {
      let code = string.utf_codepoint_to_int(point)
      code >= 0x20 && code <= 0x7E
    })
    && string.trim(value) == value
    && !{
      string.starts_with(value, "=?base64?") && string.ends_with(value, "?=")
    }
  case plain {
    True -> value
    False ->
      "=?base64?" <> bit_array.base64_encode(<<value:utf8>>, True) <> "?="
  }
}

/// Runs `post` with the sign-in's bearer token. A 401 refreshes the token
/// once and posts again (2026-07-28 basic/authorization, "Token
/// Handling"); a challenge that remains, or a 403 for a wider scope, is the
/// sign-in's to record (Error). The server refused before running anything,
/// so posting again is safe. Without a sign-in a challenge is a refusal.
pub fn authorized(
  auth: Option(
    #(
      fn(Option(String)) -> Result(Option(String), String),
      fn(Int, String) -> String,
    ),
  ),
  headers: List(#(String, String)),
  post: fn(List(#(String, String))) -> http.Outcome,
) -> Result(http.Outcome, String) {
  case auth {
    None ->
      case post(headers) {
        http.Challenged(status, _) -> Ok(http.Refused(status))
        outcome -> Ok(outcome)
      }
    Some(#(token, challenged)) ->
      authorized_with(token, challenged, headers, post)
  }
}

fn authorized_with(
  token_fn: fn(Option(String)) -> Result(Option(String), String),
  challenged_fn: fn(Int, String) -> String,
  headers: List(#(String, String)),
  post: fn(List(#(String, String))) -> http.Outcome,
) -> Result(http.Outcome, String) {
  use token <- result.try(token_fn(None))
  case post(bearer(headers, token)), token {
    http.Challenged(401, _), Some(refused) -> {
      use fresh <- result.try(token_fn(Some(refused)))
      case post(bearer(headers, fresh)) {
        http.Challenged(status, challenge) ->
          Error(challenged_fn(status, challenge))
        outcome -> Ok(outcome)
      }
    }
    http.Challenged(status, challenge), _ ->
      Error(challenged_fn(status, challenge))
    outcome, _ -> Ok(outcome)
  }
}

/// Opens a long-lived stream with the sign-in token. A challenge after a
/// 401 refreshes once; a remaining challenge records the sign-in reason.
pub fn authorized_stream(
  auth: Option(
    #(
      fn(Option(String)) -> Result(Option(String), String),
      fn(Int, String) -> String,
    ),
  ),
  headers: List(#(String, String)),
  stream: fn(List(#(String, String))) -> http.StreamEnd,
) -> Result(http.StreamEnd, String) {
  case auth {
    None ->
      case stream(headers) {
        http.StreamChallenged(_, _) -> Ok(http.Unsupported)
        end -> Ok(end)
      }
    Some(#(token, challenged)) ->
      authorized_stream_with(token, challenged, headers, stream)
  }
}

fn authorized_stream_with(
  token_fn: fn(Option(String)) -> Result(Option(String), String),
  challenged_fn: fn(Int, String) -> String,
  headers: List(#(String, String)),
  stream: fn(List(#(String, String))) -> http.StreamEnd,
) -> Result(http.StreamEnd, String) {
  use token <- result.try(token_fn(None))
  case stream(bearer(headers, token)), token {
    http.StreamChallenged(401, _), Some(refused) -> {
      use fresh <- result.try(token_fn(Some(refused)))
      unchallenged(stream(bearer(headers, fresh)), challenged_fn)
    }
    end, _ -> unchallenged(end, challenged_fn)
  }
}

fn unchallenged(
  end: http.StreamEnd,
  challenged_fn: fn(Int, String) -> String,
) -> Result(http.StreamEnd, String) {
  case end {
    http.StreamChallenged(status, challenge) ->
      Error(challenged_fn(status, challenge))
    end -> Ok(end)
  }
}

pub fn bearer(
  headers: List(#(String, String)),
  token: Option(String),
) -> List(#(String, String)) {
  case token {
    Some(token) -> [#("authorization", "Bearer " <> token), ..headers]
    None -> headers
  }
}

/// Adds one channel message's bytes to the frame arriving, and decodes the
/// frame once its newline ends it.
pub fn append_line(
  frames: Frames,
  bytes: BitArray,
  complete: Bool,
) -> Result(LineStep, String) {
  let Frames(partial, size) = frames
  let size = size + bit_array.byte_size(bytes)
  use <- bool.guard(
    when: size > http.max_message_bytes,
    return: Error("the MCP server sent a line too long"),
  )
  let partial = bytes_tree.append(partial, bytes)
  case complete {
    False -> Ok(Partial(Frames(partial, size)))
    True -> {
      let empty = Frames(bytes_tree.new(), 0)
      let messages = case
        bit_array.to_string(bytes_tree.to_bit_array(partial))
      {
        Ok("") -> []
        Ok(text) -> jsonrpc.decode(text) |> result.unwrap([])
        Error(Nil) -> []
      }
      Ok(Complete(empty, messages, size))
    }
  }
}

/// Reads the `server/discover` probe's answer: a DiscoverResult or an
/// UnsupportedProtocolVersionError names the versions a modern server
/// speaks; any other error means a server that needs `initialize`
/// (2026-07-28 basic/versioning, "Backward Compatibility"). A modern server
/// that refuses the probed version is probed again at a modern version it
/// lists ("Protocol Version Negotiation").
pub fn evaluate_discover(
  outcome: Result(Dynamic, Rejection),
) -> DiscoverAction {
  let versions = case outcome {
    Ok(value) -> {
      let decoder = {
        use versions <- decode.field(
          "supportedVersions",
          decode.list(decode.string),
        )
        decode.success(#(versions, value))
      }
      decode.run(value, decoder) |> option.from_result
    }
    Error(jsonrpc.Rejection(code:, data:, ..))
      if code == jsonrpc.unsupported_protocol_version
    ->
      decode.run(data, decode.at(["supported"], decode.list(decode.string)))
      |> result.map(fn(versions) { #(versions, dynamic.properties([])) })
      |> option.from_result
    Error(_) -> None
  }
  case versions, outcome {
    Some(#(versions, opened)), Ok(_) ->
      case first_shared(modern_versions, versions) {
        Ok(version) -> ReadyModern(version, opened)
        Error(Nil) -> check_legacy_versions(versions)
      }
    Some(#(versions, _)), Error(_) -> refused_version(versions)
    None, Error(jsonrpc.Rejection(code:, message:, ..))
      if code == jsonrpc.header_mismatch
      || code == jsonrpc.missing_client_capability
    -> DiscoverFailed("the MCP server refused server/discover: " <> message)
    None, _ -> FallbackHandshake
  }
}

fn first_shared(
  ours: List(String),
  theirs: List(String),
) -> Result(String, Nil) {
  list.find(ours, list.contains(theirs, _))
}

/// Answers a modern server that refused the probed version: a modern version
/// it lists is probed. The refusal says the server is modern, so one listing
/// no modern version albedo speaks is an error, never a fallback to
/// `initialize` (2026-07-28 basic/versioning, "Protocol Version Negotiation"
/// and "Backward Compatibility").
fn refused_version(versions: List(String)) -> DiscoverAction {
  case first_shared(modern_versions, versions) {
    Ok(version) -> RetryModern(version)
    Error(Nil) ->
      Incompatible(
        "the MCP server refused every protocol albedo speaks with it; it lists "
        <> listed(versions),
      )
  }
}

/// Falls back to `initialize` when the versions a modern server named
/// include one albedo opens that way.
fn check_legacy_versions(versions: List(String)) -> DiscoverAction {
  case first_shared(legacy, versions) {
    Ok(_) -> FallbackHandshake
    Error(Nil) ->
      Incompatible(
        "the MCP server speaks no protocol albedo supports: "
        <> listed(versions),
      )
  }
}

/// The first versions a server lists; the reason they go in is cut to one
/// line where it is shown.
fn listed(versions: List(String)) -> String {
  list.take(versions, 16) |> string.join(", ")
}

pub fn initialize_params() -> String {
  json.object([
    #("protocolVersion", json.string(offered_legacy_version)),
    #(
      "capabilities",
      json.object([
        #("extensions", json.object([#(skills_extension, json.object([]))])),
      ]),
    ),
    #(
      "clientInfo",
      json.object([
        #("name", json.string("albedo")),
        #("version", json.string("1")),
      ]),
    ),
  ])
  |> json.to_string
}

/// The version `initialize` opened and its result, or why it did not open
/// and what kind of failure that is.
pub fn evaluate_initialize(
  outcome: Result(Dynamic, Rejection),
) -> Result(#(String, Dynamic), #(String, Kind)) {
  let decoder = {
    use version <- decode.field("protocolVersion", decode.string)
    decode.success(version)
  }
  case outcome {
    Error(rejection) ->
      Error(#(
        "the MCP server refused to initialize: " <> rejection.message,
        mcp_check.Refused,
      ))
    Ok(value) ->
      case decode.run(value, decoder) {
        Error(_) ->
          Error(#(
            "the MCP server answered initialize without a protocol version",
            mcp_check.Malformed,
          ))
        Ok(version) ->
          case list.contains(legacy, version) {
            True -> Ok(#(version, value))
            False ->
              Error(#(
                "the MCP server speaks unsupported protocol " <> version,
                mcp_check.Incompatible,
              ))
          }
      }
  }
}

/// Whether the server says any of its lists can change, event types
/// included.
fn changes(capabilities: Dynamic) -> Bool {
  list_flags(capabilities) != []
}

/// The `subscriptions/listen` filter flags for the lists the server says can
/// change, event types included. A server sends only what its capabilities
/// declare, so asking for the rest would only be left out of the
/// acknowledgement.
pub fn list_flags(capabilities: Dynamic) -> List(String) {
  let core =
    list.filter_map(
      [
        #("tools", "toolsListChanged"),
        #("resources", "resourcesListChanged"),
        #("prompts", "promptsListChanged"),
      ],
      fn(kind) {
        let path = [kind.0, "listChanged"]
        case decode.run(capabilities, decode.at(path, decode.bool)) {
          Ok(True) -> Ok(kind.1)
          _ -> Error(Nil)
        }
      },
    )
  case events_changes(capabilities) {
    True -> list.append(core, ["eventsListChanged"])
    False -> core
  }
}

/// Whether the server declared that its event types can change
/// (`extensions["io.modelcontextprotocol/events"].listChanged`).
fn events_changes(capabilities: Dynamic) -> Bool {
  decode.run(
    capabilities,
    decode.at(["extensions", events_extension, "listChanged"], decode.bool),
  )
  == Ok(True)
}

pub fn subscription(
  era: Option(Era),
  capabilities: Dynamic,
  id: Int,
  session: Option(Identity),
) -> #(StringTree, List(#(String, String))) {
  let filters =
    list.map(list_flags(capabilities), fn(flag) { #(flag, json.bool(True)) })
  let extensions = case events_changes(capabilities) {
    True -> [events_extension]
    False -> []
  }
  listen_request(era, id, filters, extensions, session)
}

/// The `subscriptions/listen` request `id` that watches `uris` (2026-07-28
/// server/resources, "Subscriptions"), and its HTTP headers.
pub fn resource_subscription(
  era: Option(Era),
  uris: List(String),
  id: Int,
  session: Option(Identity),
) -> #(StringTree, List(#(String, String))) {
  let filter = [#("resourceSubscriptions", json.array(uris, json.string))]
  listen_request(era, id, filter, [], session)
}

/// The `subscriptions/listen` request `id` asking for the notifications
/// `filter` names, and its HTTP headers. `extensions` are the ones whose
/// notifications it asks for.
fn listen_request(
  era: Option(Era),
  id: Int,
  filter: List(#(String, json.Json)),
  extensions: List(String),
  session: Option(Identity),
) -> #(StringTree, List(#(String, String))) {
  let params =
    json.object([#("notifications", json.object(filter))])
    |> json.to_string
  let #(params, headers) =
    framed(era, "subscriptions/listen", params, [], extensions, session, None)
  #(jsonrpc.request(id, "subscriptions/listen", params), headers)
}

/// Reconnects a stream that dropped, after the wait the server asked for
/// and at least one that doubles with each attempt that heard nothing.
pub fn evaluate_stream_end(
  end: http.StreamEnd,
  failures: Int,
  max_failures: Int,
  max_wait_ms: Int,
) -> ListenDecision {
  case end {
    http.Unsupported | http.StreamChallenged(_, _) | http.Closed ->
      StopListening
    http.StreamSessionGone -> StreamSessionEnded
    http.Dropped(last_event, retry, heard) -> {
      let failures = case heard {
        True -> 0
        False -> failures + 1
      }
      reopen(last_event, failures, retry, max_failures, max_wait_ms)
    }
  }
}

/// What the end of a POST carrying request `id` means; `probing` says it
/// carried the `server/discover` probe, still unanswered.
pub fn evaluate_posted(
  outcome: http.Outcome,
  id: Option(Int),
  probing: Bool,
) -> PostDecision {
  case outcome, id {
    http.SessionGone, _ -> PostSessionGone
    _, None -> PostAnnounced
    // A status without a modern JSON-RPC error, or no answer at all: a
    // server that needs `initialize` (2026-07-28 streamable-http, "Backward
    // Compatibility").
    http.Finished, Some(id) | http.Refused(_), Some(id) if probing ->
      PostFallback(id)
    http.Finished, Some(id) ->
      PostFailed(
        id,
        "the MCP server answered without a response",
        mcp_check.Malformed,
      )
    http.Refused(status), Some(id) | http.Challenged(status, _), Some(id) ->
      PostFailed(
        id,
        "the MCP server answered HTTP " <> int.to_string(status),
        mcp_check.Refused,
      )
    http.TimedOut, Some(id) -> PostTimedOut(id)
    http.Failed(reason), Some(id) ->
      PostFailed(id, reason, mcp_check.Unreachable)
    http.Unreadable(reason), Some(id) ->
      PostFailed(id, reason, mcp_check.Malformed)
  }
}

/// The stream a server opened at `era` sends its own messages on; `web`
/// says it is reached over HTTP.
pub fn own_stream(era: Era, web: Bool, capabilities: Dynamic) -> OwnStream {
  case era, web {
    Modern(_), _ ->
      case changes(capabilities) {
        True -> ListChanges
        False -> NoStream
      }
    Legacy(_), True -> SessionStream
    Legacy(_), False -> NoStream
  }
}

/// Opens a stream again, the `failures`th attempt in a row that heard
/// nothing, after the wait the server asked for and at least one that
/// doubles with each such attempt; never once more than `max_failures` did.
pub fn reopen(
  last_event: String,
  failures: Int,
  retry: Option(Int),
  max_failures: Int,
  max_wait_ms: Int,
) -> ListenDecision {
  use <- bool.guard(failures > max_failures, StopListening)
  let doublings = int.clamp(failures - 1, 0, 6)
  let backoff =
    int.min(1000 * int.bitwise_shift_left(1, doublings), max_wait_ms)
  let wait =
    int.max(backoff, option.unwrap(retry, 0))
    |> int.min(max_wait_ms)
  Reconnect(last_event, failures, wait)
}

/// The headers of one HTTP request: a 2025-11-25 session's id and version
/// go on every one after `initialize`; `extra` are the message's own.
pub fn post_headers(
  headers: List(#(String, String)),
  session: Option(String),
  era: Option(Era),
  extra: List(#(String, String)),
) -> List(#(String, String)) {
  let extra = case era {
    Some(Legacy(version)) -> [#("mcp-protocol-version", version), ..extra]
    _ -> extra
  }
  let extra = case session {
    Some(session) -> [#("mcp-session-id", session), ..extra]
    None -> extra
  }
  [
    #("content-type", "application/json"),
    #("accept", "application/json, text/event-stream"),
    ..list.append(extra, headers)
  ]
}

/// Opens the server's port: newline-delimited frames in, lines out. The
/// calling process owns it.
pub fn open_port(
  executable: String,
  arguments: List(String),
  environment: subprocess.PortEnvironment,
) -> Result(Port, String) {
  albedo_ports.start(executable, [
    albedo_ports.Args(arguments),
    albedo_ports.Env(environment),
    albedo_ports.Line(line_bytes),
    albedo_ports.Binary,
    albedo_ports.UseStdio,
    albedo_ports.ExitStatus,
    albedo_ports.Hide,
  ])
}

/// The frame and the newline that ends it, as both local channels send it.
pub fn frame_line(frame: StringTree) -> BytesTree {
  bytes_tree.from_string_tree(string_tree.append(frame, "\n"))
}

pub fn classify(event: albedo_ports.Event) -> Channel {
  case event {
    albedo_ports.LineData(bytes, complete) -> Line(bytes, complete)
    albedo_ports.Exited(status) -> Exited(status)
    _ -> Other
  }
}

pub fn classify_socket(event: unix_socket.Event) -> Channel {
  case event {
    unix_socket.Line(bytes, complete) -> Line(bytes, complete)
    unix_socket.Closed -> Closed
    unix_socket.Other -> Other
  }
}

/// The params of a held request's notification as its reader hears them: the
/// refusal that ends an Events stream has its message go through `finish`,
/// as any failure a client hands out does.
pub fn held_params(
  method: String,
  params: Dynamic,
  finish: fn(String) -> String,
) -> Dynamic {
  case method {
    "notifications/events/terminated" -> with_error_message(params, finish)
    _ -> params
  }
}

/// `params` with its `error.message` as `finish` gives it back. Params
/// without one stay as they are.
fn with_error_message(
  params: Dynamic,
  finish: fn(String) -> String,
) -> Dynamic {
  let fields = decode.dict(decode.string, decode.dynamic)
  let finished = {
    use outer <- result.try(decode.run(params, fields))
    use error <- result.try(decode.run(params, decode.at(["error"], fields)))
    use message <- result.map(decode.run(
      params,
      decode.at(["error", "message"], decode.string),
    ))
    let error = dict.insert(error, "message", dynamic.string(finish(message)))
    object(dict.insert(outer, "error", object(error)))
  }
  result.unwrap(finished, params)
}

fn object(fields: Dict(String, Dynamic)) -> Dynamic {
  dict.to_list(fields)
  |> list.map(fn(field) { #(dynamic.string(field.0), field.1) })
  |> dynamic.properties
}
