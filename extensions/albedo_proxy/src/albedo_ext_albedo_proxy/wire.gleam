//// How requests reach another albedo's proxy. Its Responses route keeps each
//// stored reply with the conversation before it, so a request that continues
//// one (`types.ContinueThread`) sends only what follows. A proxy from before
//// that route takes the whole conversation on Chat Completions instead.

import albedo_env/log
import albedo_model as types
import albedo_model/cost
import albedo_model/replay
import albedo_model/thread
import albedo_openai
import albedo_openai/catalog
import albedo_openai/headers
import albedo_openai/refusal
import albedo_openai/request as openai
import albedo_openai/request_coding
import albedo_openai/stream as reducer
import albedo_process/memo
import albedo_sdk/message_content
import albedo_sdk/network_context
import albedo_sdk/projection
import albedo_sdk/transcript
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri

/// The user agent of every request this extension sends.
pub const user_agent = "albedo"

/// The API root of the proxy at `address`: a bare host gets the `/v1` every
/// proxy serves its routes under.
pub fn base_url(address: String) -> String {
  let root = catalog.root(string.trim(address))
  case uri.parse(root) {
    Ok(uri.Uri(host: Some(_), path: "", query: None, fragment: None, ..)) ->
      root <> "/v1"
    _ -> root
  }
}

/// What the proxy at a base URL serves.
type Route {
  /// Responses, with stored chains.
  Chained
  /// Chat Completions only: a proxy from before it served Responses.
  Whole
}

/// How long a proxy that lacks Responses is not asked for it again.
const whole_ms = 3_600_000

fn older() -> memo.Memo(Nil) {
  memo.new("albedo_proxy/older", decode.success(Nil))
}

fn route(client: albedo_openai.Client) -> Route {
  case memo.get(older(), client.base_url) {
    Ok(Nil) -> Whole
    Error(Nil) -> Chained
  }
}

/// Sends `request`, asking the proxy to keep the conversation only when the
/// request asks for a thread. The turn names a thread only when the proxy kept
/// one. A chain it no longer has is started again from the whole input before
/// any event is delivered.
pub fn stream(
  client: albedo_openai.Client,
  session: String,
  request: types.Request,
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, types.Error) {
  use mode <- thread.exchange(request.options.thread, forgotten)
  case route(client) {
    Chained -> chained(client, session, request, mode, on_event)
    Whole -> whole(client, session, request, on_event)
  }
}

fn forgotten(_thread: types.Thread) -> Nil {
  log.debug("the proxy no longer has this chain; sending the whole history")
}

type Answered =
  Result(#(Option(types.Thread), Option(types.Turn)), types.Error)

fn chained(
  client: albedo_openai.Client,
  session: String,
  request: types.Request,
  mode: Option(types.Thread),
  on_event: fn(types.Event) -> types.Control,
) -> Answered {
  use #(mode, fields) <- result.try(body(request, mode))
  use exchange <- result.try(
    albedo_openai.encode_request(
      albedo_openai.Client(..client, protocol: types.Responses),
      request,
      fn(_, _) {
        json.to_string_tree(json.object(fields))
        |> request_coding.encode(request_coding.Zstd, _)
        |> Ok
      },
    ),
  )
  use turn <- result.try(albedo_openai.exchange_with_recovery(
    identified(exchange, session),
    network_context.transport(),
    reducer.reducer_with(types.Responses, cost.gateway),
    on_event,
    Some(recoverable(mode)),
  ))
  case turn, mode {
    Some(_), _ | None, Some(types.ContinueThread(_)) -> Ok(#(mode, turn))
    None, _ -> {
      log.warning(
        "the proxy at "
        <> client.base_url
        <> " has no Responses route; it gets the whole history on every request until it is updated",
      )
      memo.put_for(older(), client.base_url, Nil, whole_ms)
      whole(client, session, request, on_event)
    }
  }
}

/// The mode sent and the Responses body for it. Only a request that asks for
/// a thread is stored, and only one that starts a chain says the system
/// prompt: the proxy keeps that with the chain.
pub fn body(
  request: types.Request,
  mode: Option(types.Thread),
) -> Result(#(Option(types.Thread), List(#(String, Json))), types.Error) {
  let #(mode, input) =
    thread.select(mode, list.reverse(request.input), thread.said_by_the_model)
  let request = case mode {
    Some(types.ContinueThread(_)) ->
      types.Request(..request, input:, instructions: None)
    _ -> request
  }
  // The proxy pairs a result with its own copy of the call, so ids go whole.
  use fields <- result.map(
    openai.fields_with(types.Responses, request, fn(id) { id }),
  )
  #(mode, case mode {
    None -> fields
    Some(types.StartThread) -> stored(fields)
    Some(types.ContinueThread(previous)) -> [
      #("previous_response_id", json.string(previous)),
      ..stored(fields)
    ]
  })
}

fn stored(fields: List(#(String, Json))) -> List(#(String, Json)) {
  list.key_set(fields, "store", json.bool(True))
}

/// The refusals answered by sending the request another way: a route this
/// proxy does not serve, and a chain it no longer keeps. The Responses route
/// types a provider's own 404, such as an unknown model, as `not_found`.
fn recoverable(mode: Option(types.Thread)) -> fn(Int, String) -> Bool {
  fn(status, body) {
    case status, mode {
      404, _ -> error_field(body, "type") != Ok("not_found")
      400, Some(types.ContinueThread(_)) ->
        error_field(body, "code") == Ok("previous_response_not_found")
      _, _ -> False
    }
  }
}

fn error_field(body: String, name: String) -> Result(String, json.DecodeError) {
  json.parse(body, decode.at(["error", name], decode.string))
}

fn identified(
  exchange: albedo_openai.Exchange,
  session: String,
) -> albedo_openai.Exchange {
  albedo_openai.Exchange(
    ..exchange,
    headers: list.append(
      exchange.headers,
      headers.identity(user_agent, session),
    ),
    refusal: refusal.http,
  )
}

// ---- an older proxy --------------------------------------------------------

/// The whole conversation on Chat Completions. The history keeps one shape
/// whichever route answered, so a proxy that is updated later is only sent
/// Responses items.
fn whole(
  client: albedo_openai.Client,
  session: String,
  request: types.Request,
  on_event: fn(types.Event) -> types.Control,
) -> Answered {
  use input <- result.try(chat_input(request.input))
  use exchange <- result.try(albedo_openai.encode_request(
    albedo_openai.Client(..client, protocol: types.ChatCompletions),
    types.Request(..request, input:),
    openai.encode,
  ))
  use turn <- result.try(albedo_openai.exchange(
    identified(exchange, session),
    network_context.transport(),
    reducer.reducer_with(types.ChatCompletions, cost.gateway),
    on_event,
  ))
  use turn <- result.map(responses_turn(turn))
  #(None, Some(turn))
}

/// The input as Chat Completions replays it, without the reasoning, which
/// that route would read as something the model said.
pub fn chat_input(
  input: List(types.Input),
) -> Result(List(types.Input), types.Error) {
  list.filter(input, fn(input) {
    case input {
      types.Replay(item) ->
        types.inspect_item(item, decode.at(["type"], decode.string))
        != Ok("reasoning")
      _ -> True
    }
  })
  |> list.map(transcript.Entry(_, None, None, None, None, None, False))
  |> list.reverse
  |> projection.for_model(user_agent, types.ChatCompletions, fn(item) { item })
  |> result.map(list.reverse)
  |> result.map_error(types.InvalidRequest)
}

/// `turn` with its Chat Completions message as the Responses items it says.
pub fn responses_turn(turn: types.Turn) -> Result(types.Turn, types.Error) {
  let said = fn(read) { string.concat(list.map(turn.output, read)) }
  let thinking = said(message_content.thinking_text)
  let text = said(message_content.output_text)
  let part = fn(kind, text) {
    json.object([#("type", json.string(kind)), #("text", json.string(text))])
  }
  let items =
    list.flatten([
      case thinking {
        "" -> []
        _ -> [
          json.object([
            #("type", json.string("reasoning")),
            #("summary", json.preprocessed_array([])),
            #(
              "content",
              json.preprocessed_array([part("reasoning_text", thinking)]),
            ),
          ]),
        ]
      },
      case text {
        "" -> []
        _ -> [
          json.object([
            #("type", json.string("message")),
            #("role", json.string("assistant")),
            #("content", json.preprocessed_array([part("output_text", text)])),
          ]),
        ]
      },
      list.map(turn.tool_calls, replay.function_call),
    ])
  use output <- result.map(
    list.try_map(items, types.replay_from_json(types.Responses, _))
    |> result.replace_error(types.InvalidEvent(
      "the proxy's reply could not be kept as Responses items",
    )),
  )
  types.Turn(..turn, output:)
}
