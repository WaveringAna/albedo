//// Albedo requests into Amazon Bedrock's Anthropic Messages route.
//// The body and headers are the same on bedrock-runtime and bedrock-mantle;
//// only the host differs, so one encoder covers both.

import albedo_anthropic/refusal
import albedo_anthropic/request as messages
import albedo_anthropic/stream as messages_stream
import albedo_ext_bedrock/generated/unreferenced as sub
import albedo_model.{type Error, type Request, InvalidRequest} as types
import albedo_model/cost
import albedo_openai
import albedo_sdk/network_context
import aws_sigv4.{type Credentials}
import gleam/bit_array
import gleam/bool
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/string_tree
import gleam/uri

pub type Auth {
  Bearer(key: String)
  SigV4(credentials: Credentials)
}

/// The SigV4 headers for one Bedrock request under `service`'s scope. Bedrock
/// signs `content-type: application/json` on every request, a bodiless GET
/// included, so these headers carry the content type.
pub fn signed_headers(
  credentials: Credentials,
  method method: String,
  region region: String,
  service service: String,
  host host: String,
  path path: String,
  body body: String,
  at now: Int,
) -> List(#(String, String)) {
  aws_sigv4.sign(
    aws_sigv4.Request(
      method:,
      host:,
      path:,
      headers: [#("content-type", "application/json")],
      body: bit_array.from_string(body),
    ),
    credentials,
    region:,
    service:,
    at: now,
  )
}

/// Send a signed or bearer-authenticated Messages request with its reducer.
pub fn stream(
  auth: Auth,
  base_url: String,
  now: Int,
  request: Request,
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, Error) {
  use exchange <- result.try(encode(auth, base_url, now, request))
  albedo_openai.exchange(
    exchange,
    network_context.transport(),
    messages_stream.reducer(request.model, request.tools, cost.none),
    on_event,
  )
}

pub fn encode(
  auth: Auth,
  base_url: String,
  now: Int,
  request: Request,
) -> Result(albedo_openai.Exchange, Error) {
  use <- bool.guard(
    !string.contains(string.lowercase(request.model), "claude"),
    Error(InvalidRequest(
      "this Bedrock profile serves Claude models through the Anthropic Messages route; configure an anthropic.claude* model id",
    )),
  )
  use #(host, region, service) <- result.try(target(base_url))
  use body_tree <- result.try(messages.encode_body(request))
  let body = string_tree.to_string(body_tree)
  let auth_headers = case auth {
    Bearer(key) -> [#("x-api-key", key), #("content-type", "application/json")]
    SigV4(credentials) ->
      signed_headers(
        credentials,
        method: "POST",
        region:,
        service:,
        host:,
        path: "/anthropic/v1/messages",
        body:,
        at: now,
      )
  }
  Ok(albedo_openai.Exchange(
    "https://" <> host <> "/anthropic/v1/messages",
    list.flatten([
      auth_headers,
      [
        #("anthropic-version", "2023-06-01"),
        #("accept", "text/event-stream"),
      ],
    ]),
    body_tree,
    120_000,
    None,
    8 * 1024 * 1024,
    True,
    refusal: refusal.http,
  ))
}

/// The input of Bedrock's CountTokens operation for a Messages request: the
/// InvokeModel body Claude takes, base64 as the operation wants it. It carries
/// the prompt alone, with the output limit and version that body requires.
pub fn count_input(request: Request) -> Result(json.Json, Error) {
  use <- bool.guard(
    !string.contains(string.lowercase(request.model), "claude"),
    Error(InvalidRequest(
      "this Bedrock profile serves Claude models through the Anthropic Messages route; configure an anthropic.claude* model id",
    )),
  )
  use fields <- result.try(messages.count_fields(request, None))
  use max_tokens <- result.map(types.required_output_limit(
    request,
    "Anthropic Messages",
  ))
  let body =
    json.object([
      #("anthropic_version", json.string("bedrock-2023-05-31")),
      #("max_tokens", json.int(max_tokens)),
      ..fields
    ])
  sub.encode_invoke_model_count_input(
    sub.InvokeModelCountInput(
      invoke_model: sub.InvokeModelCountBody(body: bit_array.base64_encode(
        bit_array.from_string(json.to_string(body)),
        True,
      )),
    ),
  )
}

/// `(host, region, service)` from a configured `baseUrl`. The SigV4
/// service name follows each endpoint's own IAM action namespace
/// (`bedrock:*` vs `bedrock-mantle:*`); mantle's has not been verified.
pub fn target(base_url: String) -> Result(#(String, String, String), Error) {
  let invalid =
    InvalidRequest(
      "baseUrl must be an HTTPS bedrock-runtime or bedrock-mantle AWS host with no credentials, port, query, fragment or path",
    )
  use parsed <- result.try(uri.parse(base_url) |> result.replace_error(invalid))
  use <- bool.guard(!valid_base_uri(parsed), Error(invalid))
  use host <- result.try(option.to_result(parsed.host, invalid))
  use #(service, region, suffix) <- result.try(case string.split(host, ".") {
    ["bedrock-runtime", region, ..suffix] ->
      Ok(#("bedrock", region, string.join(suffix, ".")))
    ["bedrock-mantle", region, ..suffix] ->
      Ok(#("bedrock-mantle", region, string.join(suffix, ".")))
    _ -> Error(invalid)
  })
  use <- bool.guard(
    !valid_region(region) || !valid_aws_suffix(suffix),
    Error(invalid),
  )
  Ok(#(host, region, service))
}

fn valid_base_uri(parsed: uri.Uri) -> Bool {
  parsed.scheme == Some("https")
  && parsed.userinfo == None
  && parsed.port == None
  && parsed.query == None
  && parsed.fragment == None
  && { parsed.path == "" || parsed.path == "/" }
}

fn valid_region(region: String) -> Bool {
  region != ""
  && list.all(string.to_graphemes(region), fn(char) {
    string.contains("abcdefghijklmnopqrstuvwxyz0123456789-", char)
  })
}

fn valid_aws_suffix(suffix: String) -> Bool {
  case suffix {
    "amazonaws.com"
    | "api.aws"
    | "amazonaws.com.cn"
    | "api.amazonwebservices.com.cn"
    | "c2s.ic.gov"
    | "sc2s.sgov.gov"
    | "cloud.adc-e.uk"
    | "csp.hci.ic.gov" -> True
    _ -> False
  }
}
