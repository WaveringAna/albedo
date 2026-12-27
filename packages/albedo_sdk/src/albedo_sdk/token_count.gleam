//// A provider's own count of a request's input tokens, asked of its count
//// endpoint (OpenAI `/responses/input_tokens`, Anthropic
//// `/messages/count_tokens`, Gemini `:countTokens`). Each provider extension
//// encodes its request and names where the answer is; this module sends it
//// and reads the number. Nothing here estimates a count.

import albedo_env/log
import albedo_model as types
import albedo_model/refusal
import albedo_model_stream/http
import albedo_openai
import albedo_openai/catalog
import albedo_process/memo
import albedo_sdk/network_context
import albedo_sdk/observation
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/option.{None}
import gleam/result

/// Where a count is asked and how its answer reads.
pub type Endpoint {
  Endpoint(
    url: String,
    headers: List(#(String, String)),
    /// The path of the integer count in the provider's JSON answer.
    field: List(String),
    /// The provider's failure decoder, as its streaming exchange uses.
    refusal: fn(Int, String) -> types.Error,
    absence: Absence,
  )
}

/// The Responses API's count endpoint, `/responses/input_tokens` under the
/// client's base url, with its credential. OpenAI and Mistral both serve it.
pub fn responses_endpoint(
  client: albedo_openai.Client,
  refusal: fn(Int, String) -> types.Error,
) -> Endpoint {
  Endpoint(
    catalog.root(client.base_url) <> "/responses/input_tokens",
    albedo_openai.headers(client, []),
    ["input_tokens"],
    refusal,
    NotFound,
  )
}

/// What a refusal of the count request says about the endpoint.
pub type Absence {
  /// Only a 404 or 405 does: a route that serves the endpoint refuses a
  /// request for its own reasons, and is asked again.
  NotFound
  /// Any refusal does, for a credential the endpoint is not documented to
  /// take, until the endpoint has answered a count: one that has refuses a
  /// request for its own reasons, as under `NotFound`.
  AnyRefusal
}

/// Routes that refused a count request as an absent endpoint are not asked
/// again for a day: an OpenAI-compatible gateway rarely serves the endpoint.
const absent = 86_400_000

/// How long a failure that says little about the endpoint is remembered.
const unanswered = 3_600_000

fn missing() -> memo.Memo(Bool) {
  memo.new("token_count_absent", decode.bool)
}

/// What the memo keeps an absent endpoint under: the two kinds of absence do
/// not share a route's verdict.
fn memo_key(endpoint: Endpoint) -> String {
  case endpoint.absence {
    NotFound -> endpoint.url
    AnyRefusal -> endpoint.url <> "#any-refusal"
  }
}

/// The provider's count of `body`, the request as the endpoint takes it.
/// It goes out through the streaming transport, which alone may write the
/// stored image payloads a request body refers to.
pub fn ask(endpoint: Endpoint, body: Json) -> Result(Int, types.Error) {
  let key = memo_key(endpoint)
  case memo.get(missing(), key) {
    Ok(True) -> {
      observation.count(observation.CountSkipped)
      Error(types.Unsupported("this route has no count endpoint"))
    }
    _ -> exchange(endpoint, key, body)
  }
}

fn exchange(
  endpoint: Endpoint,
  key: String,
  body: Json,
) -> Result(Int, types.Error) {
  let request =
    http.Exchange(
      endpoint.url,
      endpoint.headers,
      json.to_string_tree(body),
      30_000,
      None,
      answer_limit,
      fn(status, text) { handle_refusal(endpoint, key, status, text) },
    )
  let transport = network_context.transport()
  let started = observation.timer()
  let answer =
    http.with_body(
      request,
      transport,
      answer_limit,
      True,
      fn(_) { types.Continue },
      fn(answer) {
        json.parse(answer, decode.at(endpoint.field, decode.int))
        |> result.replace_error(types.InvalidEvent(
          "the count endpoint answered no count",
        ))
      },
    )
  observation.elapsed(observation.CountExchange, started)
  case answer {
    Ok(_) -> {
      observation.count(observation.CountAnswered)
      memo.put_for(served(), key, True, absent)
    }
    Error(error) -> {
      observation.count(case error {
        types.Refused(..) -> observation.CountRefused
        types.ConnectionError(_) | types.Timeout(..) ->
          observation.CountTransportError
        _ -> observation.CountInvalid
      })
      report(endpoint, error)
      remember_unanswered(key, error)
    }
  }
  answer
}

fn handle_refusal(
  endpoint: Endpoint,
  key: String,
  status: Int,
  text: String,
) -> types.Error {
  case endpoint.absence, status {
    NotFound, 404 | NotFound, 405 -> memo.put_for(missing(), key, True, absent)
    AnyRefusal, _ ->
      case memo.get(served(), key) {
        Ok(True) -> Nil
        _ -> memo.put_for(missing(), key, True, absent)
      }
    NotFound, _ -> Nil
  }
  endpoint.refusal(status, text)
}

/// A server without the endpoint can refuse a long request before it has read
/// it, and hang up while it is still being sent: the 404 is lost, and every
/// later request would be sent there too before its own call. An endpoint that
/// has answered a count is asked again.
fn remember_unanswered(key: String, error: types.Error) -> Nil {
  case error, memo.get(served(), key) {
    types.ConnectionError(_), Error(Nil) ->
      memo.put_for(missing(), key, True, unanswered)
    _, _ -> Nil
  }
}

/// Logs a failed count once an hour for its endpoint: the request is then
/// sized without it, so nothing else says why. An endpoint that turned out
/// absent is the expected answer of a route without one, and is not logged.
fn report(endpoint: Endpoint, error: types.Error) -> Nil {
  case
    memo.get(missing(), memo_key(endpoint)),
    memo.get(reported(), endpoint.url)
  {
    Ok(True), _ | _, Ok(True) -> Nil
    _, _ -> {
      memo.put_for(reported(), endpoint.url, True, unanswered)
      log.warning(
        "token count at "
        <> endpoint.url
        <> " failed: "
        <> refusal.describe(error),
      )
    }
  }
}

fn served() -> memo.Memo(Bool) {
  memo.new("token_count_served", decode.bool)
}

fn reported() -> memo.Memo(Bool) {
  memo.new("token_count_reported", decode.bool)
}

/// A count answer is a small object.
const answer_limit = 65_536
