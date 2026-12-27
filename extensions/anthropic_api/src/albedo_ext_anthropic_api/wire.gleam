//// Portable Anthropic Messages for custom bearer-authenticated gateways.

import albedo_anthropic/refusal
import albedo_anthropic/request as messages
import albedo_anthropic/stream as messages_stream
import albedo_anthropic/thread
import albedo_ext_anthropic_api/thinking
import albedo_model as types
import albedo_model/cost
import albedo_openai
import albedo_openai/catalog
import albedo_openai/request_coding.{type Coding}
import albedo_sdk/anthropic_files as files
import albedo_sdk/network_context
import albedo_sdk/profiles as configuration
import albedo_sdk/rotation
import albedo_sdk/token_count
import gleam/bool
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub const cache_ttl_seconds = 300

const blocks_detail = "anthropic-api.blocks"

/// Refuse unsafe URLs and header values before transport acquires a socket.
pub fn valid_endpoint(endpoint: String) -> Bool {
  endpoint != ""
  && configuration.valid_key_endpoint(endpoint)
  && !string.contains(endpoint, "\\")
  && !list_controls(endpoint)
}

fn list_controls(value: String) -> Bool {
  value
  |> string.to_utf_codepoints
  |> list.any(fn(point) {
    let value = string.utf_codepoint_to_int(point)
    value <= 32 || value == 127
  })
}

/// Sends `request`. With a `store`, its pictures go up through the
/// gateway's Files API once and by file id after; a refusal that names a
/// file id purges the cache, so the next request sends them inline.
/// `profile_headers` are the profile's own headers for this request. A
/// content-encoding among them overrides `coding`, the body coding chosen for
/// this base URL.
pub fn stream(
  store: Option(files.Store),
  client: albedo_openai.Client,
  request: types.Request,
  profile_headers: List(#(String, String)),
  coding: Option(Coding),
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, types.Error) {
  let uploaded = case store {
    Some(store) -> {
      files.ensure(
        store,
        files_api(client, profile_headers),
        owner(client),
        request,
      )
      files.source(files.snapshot(store, owner(client)), _)
    }
    None -> messages.inline
  }
  use mode <- thread.exchange(request.options.thread)
  use #(encoded_mode, exchange) <- result.try(encode(
    client,
    request,
    mode,
    uploaded,
    profile_headers,
    coding,
  ))
  let exchange = case store {
    Some(store) ->
      albedo_openai.Exchange(..exchange, refusal: fn(status, body) {
        case status >= 400 && status < 500 {
          True -> files.reject(store, owner(client), body)
          False -> Nil
        }
        refusal.http(status, body)
      })
    None -> exchange
  }
  albedo_openai.exchange_with_recovery(
    exchange,
    network_context.transport(),
    messages_stream.reducer_with_details(
      request.model,
      request.tools,
      cost.gateway,
      blocks_detail,
    ),
    on_event,
    thread.recovery(encoded_mode),
  )
  |> result.map(fn(turn) { #(encoded_mode, turn) })
}

/// The gateway's Files API, beside its `/messages`, with the profile's own
/// headers beside the gateway's key.
fn files_api(
  client: albedo_openai.Client,
  profile_headers: List(#(String, String)),
) -> files.Api {
  files.Api(
    catalog.root(client.base_url) <> "/files",
    list.append(
      [#("authorization", "Bearer " <> client.api_key)],
      profile_headers,
    ),
  )
}

/// Who owns a gateway's uploads: its root and the key's label, so two
/// gateways or two keys never share file ids.
fn owner(client: albedo_openai.Client) -> String {
  catalog.root(client.base_url) <> " " <> rotation.key_label(client.api_key)
}

fn encode(
  client: albedo_openai.Client,
  request: types.Request,
  attempt: Option(types.Thread),
  uploaded: messages.Uploaded,
  profile_headers: List(#(String, String)),
  coding: Option(Coding),
) -> Result(#(Option(types.Thread), albedo_openai.Exchange), types.Error) {
  use _ <- result.try(albedo_openai.validate_client(client))
  use <- bool.guard(
    !valid_endpoint(client.base_url)
      || !configuration.valid_api_key(client.api_key),
    Error(types.InvalidRequest("Anthropic API key or baseUrl is invalid")),
  )
  use thinking_fields <- result.try(thinking.fields(request))
  use #(mode, fields) <- result.try(messages.attempt_fields(
    request,
    Some(cache_ttl_seconds),
    Some(blocks_detail),
    uploaded,
    attempt,
  ))
  let body =
    thinking_fields
    |> list.append(fields)
    |> json.object
    |> json.to_string_tree
  let body = case coding, request_coding.sets_encoding(profile_headers) {
    Some(coding), False -> request_coding.encode(coding, body)
    _, _ -> body
  }
  Ok(#(
    mode,
    albedo_openai.Exchange(
      catalog.root(client.base_url) <> "/messages",
      albedo_openai.headers(client, request_headers(mode, profile_headers)),
      body,
      client.timeout_ms,
      None,
      client.max_event_bytes,
      True,
      refusal: refusal.http,
    ),
  ))
}

/// The headers every Messages request carries: the protocol version, a thread
/// beta when threading, then the profile's own for this request.
fn request_headers(
  mode: Option(types.Thread),
  profile_headers: List(#(String, String)),
) -> List(#(String, String)) {
  let headers = [
    #("anthropic-version", "2023-06-01"),
    ..case thread.betas(mode) {
      [] -> []
      betas -> [#("anthropic-beta", string.join(betas, ","))]
    }
  ]
  list.append(headers, profile_headers)
}

/// Messages counts a request at `/messages/count_tokens`. `profile_headers`
/// is the profile's own headers for this request.
pub fn count_endpoint(
  client: albedo_openai.Client,
  profile_headers: List(#(String, String)),
) -> token_count.Endpoint {
  token_count.Endpoint(
    catalog.root(client.base_url) <> "/messages/count_tokens",
    albedo_openai.headers(client, request_headers(None, profile_headers)),
    ["input_tokens"],
    refusal.http,
    token_count.NotFound,
  )
}

/// The request as `/messages/count_tokens` takes it.
pub fn count_body(request: types.Request) -> Result(json.Json, types.Error) {
  messages.count_fields(request, Some(blocks_detail))
  |> result.map(json.object)
}
