//// The extension-facing HTTP API contract: problem failures, bounded JSON
//// replies, strict request decoding, which representations a route offers,
//// preconditions, revision validators, and paging tokens. The daemon's HTTP
//// adapter and extension services share these definitions so both follow
//// the same wire conventions. `albedo_web` reads Accept headers and makes
//// content validators, and `albedo_clock.format_rfc3339` writes timestamps.

import albedo_bytes
import albedo_bytes/scalars
import albedo_clock
import albedo_json
import albedo_sdk/hosts
import albedo_web/accept
import albedo_wire/common
import albedo_wire_operations as ops
import albedo_wire_params as params
import albedo_wire_router as router
import gleam/bit_array
import gleam/bool
import gleam/bytes_tree
import gleam/crypto
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/http.{Patch}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree
import gleam/uri
import mist

/// Canonical cached host facts, shared by core and extension resources.
pub fn wire_host(observation: hosts.Observation) -> common.Host {
  common.Host(
    step: Some(
      option.then(observation.step, fn(step) {
        common.host_step_from_string(step) |> option.from_result
      }),
    ),
    target: observation.target,
    state: common.host_state_from_string(observation.state)
      |> result.unwrap(common.HostStateUnknown),
    detail: option.map(observation.detail, fn(detail) {
      common.SafeReason(
        code: observation.state,
        detail: scalars.take(detail, 4096),
      )
    }),
    observed_at: None,
    os: option.map(observation.host, fn(host) { host.os }),
    architecture: option.map(observation.host, fn(host) { host.arch }),
    home: option.map(observation.host, fn(host) { host.home }),
    authentication: option.map(observation.control, fn(control) {
      common.HostAuthentication(
        instructions: "Authenticate this SSH target in a terminal, then start a new probe.",
        ssh_target: observation.target,
        control_path: Some(control),
      )
    }),
  )
}

pub const response_limit = 1_048_576

pub type Failure {
  Failure(status: Int, code: String, detail: String)
}

pub fn fail(failure: Failure) -> response.Response(mist.ResponseData) {
  problem(failure.status, failure, None)
}

/// A stored decision can carry an original HTTP status separately from its detail.
pub fn problem(
  status: Int,
  failure: Failure,
  decision: Option(common.ProblemDecision),
) -> response.Response(mist.ResponseData) {
  let body =
    common.Problem(
      title: failure.code,
      status: failure.status,
      detail: failure.detail,
      code: failure.code,
      fields: None,
      decision:,
    )
  reply(status, common.encode_problem(body))
  |> response.set_header("content-type", "application/problem+json")
}

pub fn reply(
  status: Int,
  value: json.Json,
) -> response.Response(mist.ResponseData) {
  let encoded = json.to_string_tree(value)
  bounded(
    status,
    string_tree.byte_size(encoded),
    bytes_tree.from_string_tree(encoded),
  )
}

pub fn raw(
  status: Int,
  encoded: String,
) -> response.Response(mist.ResponseData) {
  bounded(
    status,
    string.code_unit_size(encoded),
    bytes_tree.from_string(encoded),
  )
}

/// Serve untrusted bytes without letting a browser render them on the API origin.
pub fn download(bytes: BitArray) -> response.Response(mist.ResponseData) {
  response.new(200)
  |> response.set_header("content-type", "application/octet-stream")
  |> response.set_header("content-disposition", "attachment")
  |> response.set_header("x-content-type-options", "nosniff")
  |> response.set_header(
    "content-security-policy",
    "sandbox; default-src 'none'",
  )
  |> response.set_header("cache-control", "no-store")
  |> response.set_body(mist.Bytes(bytes_tree.from_bit_array(bytes)))
}

/// A 204 reply with an empty body that no cache keeps.
pub fn no_content() -> response.Response(mist.ResponseData) {
  response.new(204)
  |> response.set_header("cache-control", "no-store")
  |> response.set_body(mist.Bytes(bytes_tree.new()))
}

fn bounded(
  status: Int,
  size: Int,
  body: bytes_tree.BytesTree,
) -> response.Response(mist.ResponseData) {
  case size > response_limit {
    True ->
      fail(Failure(
        503,
        "response_limit",
        "response exceeds its encoded byte limit",
      ))
    False ->
      response.new(status)
      |> response.set_header("content-type", "application/json")
      |> response.set_header("cache-control", "no-store")
      |> response.set_body(mist.Bytes(body))
  }
}

/// The encoded byte length of `value`, counted without flattening it.
pub fn encoded_size(value: json.Json) -> Int {
  string_tree.byte_size(json.to_string_tree(value))
}

pub fn invalid(detail: String) -> Failure {
  Failure(400, "invalid_request", detail)
}

pub fn reason(code: String, detail: String) -> json.Json {
  common.encode_safe_reason(common.SafeReason(code, scalar_prefix(detail, 4096)))
}

/// The one JSON value in `bytes`, refusing duplicate keys and trailing
/// content, with the detail an `invalid` failure reports.
fn strict_json(bytes: BitArray) -> Result(Dynamic, String) {
  albedo_json.decode(bytes)
  |> result.map_error(fn(error) {
    case error {
      albedo_json.DuplicateKey -> "JSON contains a duplicate key"
      albedo_json.TrailingContent -> "JSON has trailing content"
      albedo_json.Invalid -> "request is not valid JSON"
    }
  })
}

/// Why a client-chosen resource id is refused.
pub type IdentityFailure {
  /// Not a lowercase UUIDv7.
  IdentityInvalid
  /// Created more than five minutes ahead of the daemon's albedo_clock.
  IdentityFuture
  /// Created more than seven days before the daemon's albedo_clock.
  IdentityExpired
}

/// Accept a client-chosen UUIDv7 resource identity within the clock window.
pub fn validate_id(id: String, now: Int) -> Result(Nil, IdentityFailure) {
  case uuid_v7_timestamp(bit_array.from_string(id)) {
    Error(Nil) -> Error(IdentityInvalid)
    Ok(timestamp) if timestamp > now + 300_000 -> Error(IdentityFuture)
    Ok(timestamp) if timestamp < now - 604_800_000 -> Error(IdentityExpired)
    Ok(_) -> Ok(Nil)
  }
}

/// The 48-bit millisecond timestamp of a lowercase UUIDv7. Like the `$` of
/// the regular expression this replaced, one final newline is allowed.
pub fn uuid_v7_timestamp(id: BitArray) -> Result(Int, Nil) {
  case id {
    <<
      first:bytes-size(8),
      "-":utf8,
      second:bytes-size(4),
      "-7":utf8,
      third:bytes-size(3),
      "-":utf8,
      variant,
      fourth:bytes-size(3),
      "-":utf8,
      fifth:bytes-size(12),
      end:bytes,
    >>
      if variant == 0x38 || variant == 0x39 || variant == 0x61 || variant == 0x62
    ->
      case
        { end == <<>> || end == <<"\n":utf8>> }
        && list.all([first, second, third, fourth, fifth], lower_hex)
      {
        True ->
          bit_array.append(first, second)
          |> bit_array.to_string
          |> result.try(int.base_parse(_, 16))
        False -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn lower_hex(bytes: BitArray) -> Bool {
  case bytes {
    <<>> -> True
    <<byte, rest:bytes>> ->
      { { byte >= 0x30 && byte <= 0x39 } || { byte >= 0x61 && byte <= 0x66 } }
      && lower_hex(rest)
    _ -> False
  }
}

pub fn resource(url: String, etag: String, value: json.Json) -> json.Json {
  json.object([
    #("url", json.string(url)),
    #("etag", json.string(etag)),
    #("value", value),
  ])
}

/// Quoted ID/revision validator for a trusted namespace, without hashing.
pub fn revision_etag(namespace: String, id: Int, revision: Int) -> String {
  revision_etag_key(namespace, int.to_string(id), revision)
}

/// Quoted string-ID/revision validator for a trusted namespace, without hashing.
pub fn revision_etag_key(
  namespace: String,
  id: String,
  revision: Int,
) -> String {
  "\"" <> namespace <> "-" <> id <> "-" <> int.to_string(revision) <> "\""
}

/// Encode a JSON reply with an `etag` header.
pub fn reply_with_etag(
  status: Int,
  etag: String,
  value: json.Json,
) -> response.Response(mist.ResponseData) {
  reply(status, value)
  |> response.set_header("etag", etag)
}

/// Encode a `201 Created` JSON reply with a `location` header. A mutation
/// envelope carries its resource's validator in the body, so it sends no
/// `etag` header.
pub fn created(
  location: String,
  value: json.Json,
) -> response.Response(mist.ResponseData) {
  reply(201, value)
  |> response.set_header("location", location)
}

/// Encode a `201 Created` JSON reply with `location` and `etag` headers, for
/// a created resource whose representation is the body itself.
pub fn created_with_etag(
  location: String,
  etag: String,
  value: json.Json,
) -> response.Response(mist.ResponseData) {
  created(location, value)
  |> response.set_header("etag", etag)
}

pub type Notification {
  NotRequested
  Queued
  Failed(detail: String)
}

pub fn wire_notification(status: Notification) -> common.Notification {
  case status {
    NotRequested ->
      common.Notification(common.NotificationStateNotRequested, None, None)
    Queued -> common.Notification(common.NotificationStateQueued, None, None)
    Failed(detail) ->
      common.Notification(
        common.NotificationStateFailed,
        Some("notification_failed"),
        Some(detail),
      )
  }
}

pub fn deletion(
  id: String,
  notification: Notification,
) -> response.Response(mist.ResponseData) {
  reply(
    200,
    common.encode_extension_deletion(common.ExtensionDeletion(
      id:,
      notification: wire_notification(notification),
    )),
  )
}

/// A continuation token carrying only bounded projection state,
/// authenticated against its resource and query by `binding`. It expires
/// after 15 minutes. No storage identifiers are accepted as cursors.
pub fn page_token(secret: String, binding: String, state: String) -> String {
  let payload =
    json.object([
      #("binding", json.string(binding)),
      #("expires", json.int(albedo_clock.system_ms() + 900_000)),
      #("state", json.string(state)),
    ])
    |> json.to_string
  let encoded =
    bit_array.base64_url_encode(bit_array.from_string(payload), False)
  let mac = token_mac(secret, encoded)
  encoded <> "." <> bit_array.base64_url_encode(mac, False)
}

/// Why a continuation token carries no state: it lapsed, or it is not one this
/// resource and query issued.
pub type PageStateError {
  ContinuationExpired
  ContinuationInvalid
}

/// The spelling of `error` where it is shown as a reason.
fn page_state_code(error: PageStateError) -> String {
  case error {
    ContinuationExpired -> "continuation_expired"
    ContinuationInvalid -> "invalid_continuation"
  }
}

/// The HTTP failure for a rejected pagination continuation token.
pub fn page_failure(error: PageStateError) -> Failure {
  Failure(400, page_state_code(error), case error {
    ContinuationExpired -> "pagination continuation expired"
    ContinuationInvalid ->
      "pagination continuation does not belong to this resource and query"
  })
}

/// Decode and verify the optional `next` continuation token in `query` for
/// `binding`.
pub fn page_cursor(
  secret: String,
  query: List(#(String, String)),
  binding: String,
) -> Result(Option(String), Failure) {
  page_continuation(
    secret,
    binding,
    list.key_find(query, "next") |> option.from_result,
  )
}

/// Authenticate a generated query's optional continuation before using its state.
pub fn page_continuation(
  secret: String,
  binding: String,
  next: Option(String),
) -> Result(Option(String), Failure) {
  case next {
    None -> Ok(None)
    Some(token) ->
      page_state(secret, binding, token)
      |> result.map(Some)
      |> result.map_error(page_failure)
  }
}

/// Integer-keyed collections start at zero and resume at the last returned ID.
pub fn page_start(
  secret: String,
  binding: String,
  next: Option(String),
  identifier: fn(String) -> Result(Int, Failure),
) -> Result(Int, Failure) {
  use cursor <- result.try(page_continuation(secret, binding, next))
  case cursor {
    None -> Ok(0)
    Some(state) -> identifier(state)
  }
}

/// The state a `page_token` for `binding` carries.
pub fn page_state(
  secret: String,
  binding: String,
  token: String,
) -> Result(String, PageStateError) {
  use #(encoded, signature) <- result.try(
    case string.code_unit_size(token) <= 16_384 {
      True ->
        case string.split(token, ".") {
          [encoded, signature] -> Ok(#(encoded, signature))
          _ -> Error(ContinuationInvalid)
        }
      False -> Error(ContinuationInvalid)
    },
  )
  use mac <- result.try(
    albedo_bytes.base64_url_decode(signature)
    |> result.replace_error(ContinuationInvalid),
  )
  use <- bool.guard(
    !crypto.secure_compare(token_mac(secret, encoded), mac),
    Error(ContinuationInvalid),
  )
  use payload <- result.try(
    albedo_bytes.base64_url_decode(encoded)
    |> result.try(fn(bytes) { strict_json(bytes) |> result.replace_error(Nil) })
    |> result.replace_error(ContinuationInvalid),
  )
  let continuation = {
    use bound <- decode.field("binding", decode.string)
    use state <- decode.field("state", decode.string)
    use expires <- decode.field("expires", decode.int)
    decode.success(#(bound, state, expires))
  }
  case decode.run(payload, continuation) {
    Ok(#(bound, state, expires)) if bound == binding ->
      case expires > albedo_clock.system_ms() {
        True -> Ok(state)
        False -> Error(ContinuationExpired)
      }
    _ -> Error(ContinuationInvalid)
  }
}

fn token_mac(secret: String, encoded: String) -> BitArray {
  crypto.hmac(
    bit_array.from_string(encoded),
    crypto.Sha256,
    bit_array.from_string(secret),
  )
}

/// At most `limit` bytes of `text` from byte `offset`, ending on a UTF-8
/// boundary: the slice, where it ends, and whether that is the end of
/// `text`. `offset` must be the end of `text` or a byte that is not a UTF-8
/// continuation byte, so a slice never starts inside a character. Only bytes
/// are inspected, so `text` may be any binary.
pub fn content_slice(
  text: String,
  offset: Int,
  limit: Int,
) -> Result(#(String, Int, Bool), String) {
  let size = string.code_unit_size(text)
  case
    offset >= 0
    && offset <= size
    && { offset == size || !continuation(byte_at(text, offset)) }
  {
    False -> Error("invalid content offset")
    True -> {
      let end = utf8_end(text, int.min(size, offset + limit), size)
      Ok(#(binary_part(text, offset, end - offset), end, end == size))
    }
  }
}

fn utf8_end(text: String, end: Int, size: Int) -> Int {
  case end == size, end == 0 {
    True, _ -> end
    False, True -> 0
    False, False ->
      case continuation(byte_at(text, end)) {
        True -> utf8_end(text, end - 1, size)
        False -> end
      }
  }
}

/// A UTF-8 continuation byte, `10xxxxxx`.
fn continuation(byte: Int) -> Bool {
  int.bitwise_and(byte, 0xC0) == 0x80
}

pub fn content_preview(text: String, limit: Int) -> String {
  content_slice(text, 0, limit)
  |> result.map(fn(slice) { slice.0 })
  |> result.unwrap("")
}

/// Retain each native item alongside the JSON used to measure its size.
pub fn bounded_items(
  items: List(item),
  budget: Int,
  overhead: Int,
  encode: fn(item) -> json.Json,
) -> List(#(item, json.Json)) {
  bounded_prefix(
    items,
    budget,
    fn(item) {
      let value = encode(item)
      Ok(#(value, encoded_size(value) + overhead))
    },
    [],
  )
  |> result.unwrap([])
}

/// Build each resource once and retain its encoded row for the page descriptor.
pub fn bounded_resources(
  items: List(item),
  budget: Int,
  overhead: Int,
  resource: fn(item) -> value,
  encode: fn(value) -> json.Json,
) -> #(List(value), List(#(item, json.Json))) {
  bounded_prefix(
    items,
    budget,
    fn(item) {
      let value = resource(item)
      let encoded = encode(value)
      Ok(#(#(value, encoded), encoded_size(encoded) + overhead))
    },
    [],
  )
  |> result.unwrap([])
  |> list.map(fn(entry) { #(entry.1.0, #(entry.0, entry.1.1)) })
  |> list.unzip
}

/// A client page includes both resources and rows embedding those resources.
/// Reserve space for the rows, and resume after the last resource that fit.
pub fn resource_page(
  items: List(item),
  limit: Int,
  home: String,
  binding: String,
  resource: fn(item) -> value,
  encode: fn(value) -> json.Json,
  id: fn(value) -> String,
) -> #(List(value), List(#(item, json.Json)), Option(String)) {
  let #(resources, rows) =
    bounded_resources(items, 350_000, 0, resource, encode)
  let supplied = list.length(items)
  let next =
    next_page_token(
      home,
      binding,
      supplied == limit || list.length(resources) < supplied,
      list.last(resources) |> result.map(id),
    )
  #(resources, rows, next)
}

/// Keep the longest prefix whose measured sizes fit `budget`. A measurement
/// error stops traversal and becomes the result.
pub fn bounded_prefix(
  items: List(item),
  budget: Int,
  measure: fn(item) -> Result(#(encoded, Int), Failure),
  kept: List(#(item, encoded)),
) -> Result(List(#(item, encoded)), Failure) {
  case items {
    [] -> Ok(list.reverse(kept))
    [item, ..rest] -> {
      use #(encoded, size) <- result.try(measure(item))
      case size > budget {
        True -> Ok(list.reverse(kept))
        False ->
          bounded_prefix(rest, budget - size, measure, [
            #(item, encoded),
            ..kept
          ])
      }
    }
  }
}

pub fn next_page_token(
  home: String,
  binding: String,
  has_more: Bool,
  last_state: Result(String, Nil),
) -> Option(String) {
  case has_more, last_state {
    True, Ok(state) -> Some(page_token(home, binding, state))
    _, _ -> None
  }
}

/// Decode a stored JSON document with the same syntax and duplicate-key
/// checks as a request body.
pub fn json_value(
  encoded: String,
  decoder: decode.Decoder(a),
) -> Result(a, Failure) {
  use value <- result.try(
    strict_json(bit_array.from_string(encoded))
    |> result.map_error(invalid),
  )
  decode_fields(value, decoder)
}

/// Decode a strict JSON payload from `bytes`, refusing duplicate keys and
/// trailing content.
pub fn strict_json_bytes(bytes: BitArray) -> Result(Dynamic, Failure) {
  strict_json(bytes) |> result.map_error(invalid)
}

fn decode_fields(
  raw: Dynamic,
  decoder: decode.Decoder(value),
) -> Result(value, Failure) {
  decode.run(raw, decoder)
  |> result.replace_error(invalid("request fields have invalid values"))
}

/// The generated decoder owns the schema of an already parsed route body.
pub fn matched_schema(
  matched: Matched,
  decoder: decode.Decoder(value),
) -> Result(value, Failure) {
  use raw <- result.try(option.to_result(
    matched.body,
    invalid("request body is required"),
  ))
  decode_fields(raw, decoder)
}

/// Read a body whose generated decoder checks the full schema, including
/// unknown fields. Keep media type, syntax and duplicate-key checks here.
pub fn schema_body(
  req: request.Request(BitArray),
  decoder: decode.Decoder(value),
) -> Result(value, Failure) {
  use value <- result.try(json_body(req))
  decode_fields(value, decoder)
}

/// Read JSON with strict syntax and duplicate-key checks, leaving field policy to the caller.
pub fn json_body(req: request.Request(BitArray)) -> Result(Dynamic, Failure) {
  let expected = case req.method {
    Patch -> "application/merge-patch+json"
    _ -> "application/json"
  }
  use _ <- result.try(case request.get_header(req, "content-type") {
    Ok(content_type) ->
      case
        string.split(content_type, ";")
        |> list.first
        |> result.map(fn(value) { string.lowercase(string.trim(value)) })
      {
        Ok(media_type) if media_type == expected -> Ok(Nil)
        _ ->
          Error(Failure(
            415,
            "unsupported_media_type",
            "unsupported request media type",
          ))
      }
    Error(_) ->
      Error(Failure(
        415,
        "unsupported_media_type",
        "a JSON content type is required",
      ))
  })
  strict_json_bytes(req.body)
}

pub fn empty_body(req: request.Request(BitArray)) -> Result(Nil, Failure) {
  case bit_array.byte_size(req.body) {
    0 -> Ok(Nil)
    _ -> schema_body(req, common.empty_request_decoder()) |> result.replace(Nil)
  }
}

pub fn parameters(
  req: request.Request(a),
  allowed: List(String),
) -> Result(List(#(String, String)), Failure) {
  use fields <- result.try(
    uri.parse_query(option.unwrap(req.query, ""))
    |> result.replace_error(invalid("query is malformed")),
  )
  let keys = list.map(fields, fn(field) { field.0 })
  case
    list.all(keys, list.contains(allowed, _))
    && list.length(keys) == dict.size(dict.from_list(fields))
  {
    True -> Ok(fields)
    False -> Error(invalid("query contains an unknown or repeated parameter"))
  }
}

/// Decode the parameters of a buffered route. A malformed page token has
/// the same problem code as a token that fails authentication.
pub fn decode_query(
  matched: Matched,
  decoder: fn(List(#(String, String))) -> Result(value, params.ParamError),
) -> Result(value, Failure) {
  decoder(matched.query)
  |> result.map_error(fn(error) {
    case error {
      params.InvalidParameter("next", _) -> page_failure(ContinuationInvalid)
      _ -> parameter_failure(error)
    }
  })
}

/// Services with their own admission order can decode the output of route_query.
pub fn decode_query_fields(
  fields: List(#(String, String)),
  decoder: fn(List(#(String, String))) -> Result(value, params.ParamError),
) -> Result(value, Failure) {
  decoder(fields) |> result.map_error(parameter_failure)
}

/// Parse and decode a request's query string with a generated parameter decoder.
pub fn decode_query_request(
  req: request.Request(a),
  decoder: fn(List(#(String, String))) -> Result(value, params.ParamError),
) -> Result(value, Failure) {
  decode_query_request_with_pairs(req, decoder)
  |> result.map(fn(parsed) { parsed.0 })
}

/// Parse and decode a request's query string, keeping the raw pairs for page bindings.
pub fn decode_query_request_with_pairs(
  req: request.Request(a),
  decoder: fn(List(#(String, String))) -> Result(value, params.ParamError),
) -> Result(#(value, List(#(String, String))), Failure) {
  use pairs <- result.try(
    uri.parse_query(option.unwrap(req.query, ""))
    |> result.replace_error(invalid("query is malformed")),
  )
  decoder(pairs)
  |> result.map(fn(query) { #(query, pairs) })
  |> result.map_error(parameter_failure)
}

/// Required conditional headers distinguish missing validators (428) from
/// malformed values (400). Compare a valid validator at the point of use.
pub fn decode_headers(
  req: request.Request(a),
  decoder: fn(List(#(String, String))) -> Result(value, params.ParamError),
) -> Result(value, Failure) {
  decoder(req.headers)
  |> result.map_error(fn(error) {
    case error {
      params.MissingParameter("Albedo-Attachment-Token") ->
        missing_attachment_token
      params.MissingParameter("If-Match") -> missing_match
      params.MissingParameter("If-None-Match") -> missing_creation
      _ -> parameter_failure(error)
    }
  })
}

fn parameter_failure(error: params.ParamError) -> Failure {
  case error {
    params.MissingParameter(name) -> invalid(name <> " is required")
    params.InvalidParameter("Albedo-Attachment-Token", _) ->
      invalid("attachment token is malformed")
    params.InvalidParameter(name, _) -> invalid("invalid " <> name)
    params.UnknownParameter(_) | params.DuplicateParameter(_) ->
      invalid("unknown or repeated parameter")
  }
}

/// Query schemas count Unicode scalars. Workspace keys also have a byte limit.
pub fn workspace_key(workspace: String) -> Result(String, Failure) {
  use <- bool.guard(
    string.code_unit_size(workspace) > 4096,
    Error(invalid("workspace exceeds its byte limit")),
  )
  Ok(workspace)
}

/// Positive signed 64-bit keys used in paths and page state.
pub fn resource_id(text: String, kind: String) -> Result(Int, Failure) {
  case int.parse(text) {
    Ok(id) if id > 0 && id <= 9_223_372_036_854_775_807 -> Ok(id)
    _ -> Error(invalid("invalid " <> kind <> " id"))
  }
}

/// Compare an already decoded If-Match with the current representation.
pub fn check_match(observed: String, current: String) -> Result(Nil, Failure) {
  use <- bool.guard(
    observed != current,
    Error(Failure(
      412,
      "precondition_failed",
      "the observed resource has changed",
    )),
  )
  Ok(Nil)
}

/// The credentials of the request's `Authorization: Bearer` header. The
/// scheme compares without case and one or more spaces follow it
/// (RFC 9110 section 11.1, RFC 6750 section 2.1).
pub fn bearer(req: request.Request(a)) -> Result(String, Nil) {
  use value <- result.try(request.get_header(req, "authorization"))
  use #(scheme, credentials) <- result.try(string.split_once(value, " "))
  case string.lowercase(scheme), drop_spaces(credentials) {
    "bearer", "" -> Error(Nil)
    "bearer", token -> Ok(token)
    _, _ -> Error(Nil)
  }
}

fn drop_spaces(text: String) -> String {
  case text {
    " " <> rest -> drop_spaces(rest)
    _ -> text
  }
}

pub const missing_attachment_token =
  Failure(400, "attachment_token_required", "an attachment token is required")

const missing_match =
  Failure(428, "precondition_required", "If-Match is required")

const missing_creation =
  Failure(428, "precondition_required", "If-None-Match: * is required")

@external(erlang, "binary", "part")
fn binary_part(text: String, start: Int, length: Int) -> String

@external(erlang, "binary", "at")
fn byte_at(text: String, position: Int) -> Int

pub fn accepts_json(req: request.Request(a)) -> Result(Nil, Failure) {
  accepts_media(req, "application/json")
}

fn accepts_media(
  req: request.Request(a),
  media: String,
) -> Result(Nil, Failure) {
  case request.get_header(req, "accept") {
    Error(_) -> Ok(Nil)
    Ok(header) -> {
      let ranges = case string.code_unit_size(header) <= 8192 {
        True -> accept.parse(header)
        False -> Error(Nil)
      }
      case ranges {
        Ok(ranges) ->
          case accept.media_quality(ranges, media) > 0 {
            True -> Ok(Nil)
            False ->
              Error(Failure(
                406,
                "not_acceptable",
                "Unsupported response media type",
              ))
          }
        Error(_) ->
          Error(Failure(406, "not_acceptable", "Invalid Accept header"))
      }
    }
  }
}

pub fn scalar_prefix(text: String, limit: Int) -> String {
  scalars.take(text, limit)
}

/// A service selects its business handler by generated route. The captures
/// stay on the variant that declares them.
pub type Routes(ctx) {
  Routes(
    name: String,
    handle: fn(ctx, request.Request(BitArray), router.Route, Matched) ->
      Result(response.Response(mist.ResponseData), Failure),
  )
}

pub type Matched {
  Matched(query: List(#(String, String)), body: Option(Dynamic))
}

/// Restore the extension mount for the generated matcher. The server has
/// already split the path, so escaped delimiters stay in their own segment.
pub fn route(
  name: String,
  method: http.Method,
  path: List(String),
) -> Result(router.Route, router.Failure) {
  router.route(http.method_to_string(method), ["extensions", name, ..path])
}

pub fn not_found() -> Failure {
  Failure(404, "not_found", "resource not found")
}

/// Use the methods of the most specific matching OpenAPI path.
pub fn allow(
  methods: List(String),
  detail: String,
) -> response.Response(mist.ResponseData) {
  fail(Failure(405, "method_not_allowed", detail))
  |> response.set_header(
    "allow",
    methods |> list.map(string.uppercase) |> list.unique |> string.join(", "),
  )
}

pub fn route_query(
  req: request.Request(a),
  route: router.Route,
) -> Result(List(#(String, String)), Failure) {
  operation_query(req, router.operation(route))
}

fn operation_query(
  req: request.Request(a),
  operation: ops.Operation,
) -> Result(List(#(String, String)), Failure) {
  let names =
    list.filter_map(operation.parameters, fn(param) {
      case param.location {
        "query" -> Ok(param.name)
        _ -> Error(Nil)
      }
    })
  parameters(req, names)
}

/// Resolve the path and method before checking Accept, query or body. Leave
/// opaque bodies intact so the owner can verify signatures on the exact bytes.
pub fn dispatch(
  routes: Routes(ctx),
  ctx: ctx,
  path: List(String),
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  case route(routes.name, req.method, path) {
    Error(router.NotFound) -> fail(not_found())
    Error(router.MethodNotAllowed(methods)) ->
      allow(methods, "method is not allowed for this resource")
    Ok(selected) -> {
      let operation = router.operation(selected)
      let outcome = {
        use _ <- result.try(accepts_json(req))
        use query <- result.try(operation_query(req, operation))
        use body <- result.try(
          case operation.request, operation.body_required, req.body {
            [], _, _ -> empty_body(req) |> result.replace(None)
            [ops.Media(content_type: "*/*", ..)], _, _ | _, False, <<>> ->
              Ok(None)
            _, _, _ -> json_body(req) |> result.map(Some)
          },
        )
        routes.handle(ctx, req, selected, Matched(query, body))
      }
      case outcome {
        Ok(reply) -> reply
        Error(failure) -> fail(failure)
      }
    }
  }
}
