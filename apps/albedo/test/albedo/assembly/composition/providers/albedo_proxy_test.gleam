//// The albedo-proxy provider over a real loopback server that answers as a
//// proxy does. The defects: a chain the proxy forgot that fails the turn, or
//// that shows events before it is started over; a proxy from before Responses
//// that cannot be used, or is asked for the route on every request; and a
//// history over the proxy's body limit read as an ordinary refusal.

import albedo/runtime/services/core_store
import albedo/support/http_request
import albedo/support/scratch
import albedo/support/store_fixture
import albedo/support/tcp
import albedo_ext_albedo_proxy
import albedo_model as types
import albedo_protect
import albedo_sdk/extension
import albedo_sdk/key_environment
import albedo_sdk/store
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}

const sse = [#("content-type", "text/event-stream")]

const plain = [#("content-type", "application/json")]

const answered =
  "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_2\"}}\n\ndata: {\"type\":\"response.reasoning.delta\",\"output_index\":0,\"delta\":\"hm\"}\n\ndata: {\"type\":\"response.output_text.delta\",\"output_index\":1,\"delta\":\"hello\"}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_2\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"hello\"}]}],\"usage\":{\"input_tokens\":7,\"output_tokens\":2}}}\n\n"

const blocked =
  "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_2\"}}\n\ndata: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"resp_2\",\"incomplete_details\":{\"reason\":\"content_filter\"},\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"refusal\",\"refusal\":\"cyber: not this\"}]}]}}\n\n"

const chatted =
  "data: {\"id\":\"chatcmpl_1\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hello\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"

const forgotten =
  "{\"error\":{\"message\":\"Previous response with id 'resp_1' not found.\",\"type\":\"invalid_request\",\"code\":\"previous_response_not_found\",\"param\":\"previous_response_id\"}}"

const oversized =
  "{\"type\":\"error\",\"error\":{\"type\":\"request_too_large\",\"message\":\"request body exceeds 1000 bytes\"}}"

/// One request the server heard: its path and its decoded body.
type Heard {
  Heard(path: String, coding: Result(String, Nil), body: Dynamic)
}

type Answer =
  fn(Heard) -> #(Int, List(#(String, String)), String)

fn request(thread: Option(types.Thread)) -> types.Request {
  types.Request(
    "claude/opus",
    Some("be brief"),
    [types.User("hi"), types.Assistant("yes?"), types.User("more")],
    [],
    None,
    types.Options(..types.defaults, thread:),
  )
}

pub fn a_forgotten_chain_starts_over_before_any_event_test() -> Nil {
  use upstream, heard <- with_proxy(fn(heard) {
    case field(heard, ["previous_response_id"], decode.string) {
      Ok(_) -> #(400, plain, forgotten)
      Error(_) -> #(200, sse, answered)
    }
  })
  let #(events, outcome) =
    streamed(upstream, request(Some(types.ContinueThread("resp_1"))))
  let assert Ok(turn) = outcome
  assert turn.thread == Some("resp_2")
  assert turn.usage == Some(types.Usage(7, 2, None, None, None, None, None))
  assert list.filter(events, shown)
    == [
      types.Started("resp_2"),
      types.ThinkingDelta("hm"),
      types.TextDelta(1, 0, "hello"),
    ]
  let assert [first, second] = drain(heard)
  assert first.coding == Ok("zstd")
  assert field(first, ["previous_response_id"], decode.string) == Ok("resp_1")
  assert inputs(first) == 1
  // The whole history, its system prompt first, and still kept.
  assert inputs(second) == 4
  assert field(second, ["store"], decode.bool) == Ok(True)
}

pub fn a_blocked_reply_keeps_its_explanation_test() -> Nil {
  use upstream, _ <- with_proxy(fn(_) { #(200, sse, blocked) })
  let #(_, outcome) = streamed(upstream, request(Some(types.StartThread)))
  let assert Ok(turn) = outcome
  assert turn.finish == types.ContentFiltered(None, Some("cyber: not this"))
}

pub fn a_proxy_without_responses_is_asked_once_test() -> Nil {
  use upstream, heard <- with_proxy(fn(heard) {
    case heard.path {
      "/v1/chat/completions" -> #(200, sse, chatted)
      _ -> #(404, plain, "{\"error\":{\"message\":\"no such proxy route\"}}")
    }
  })
  let send = fn(thread) {
    let assert Ok(turn) = streamed(upstream, request(thread)).1
    // Nothing was kept, and the reply joins the history in its usual shape.
    assert turn.thread == None
    let assert [item] = turn.output
    assert types.replay_protocol(item) == types.Responses
  }
  send(Some(types.StartThread))
  send(Some(types.ContinueThread("resp_1")))
  send(None)
  assert list.map(drain(heard), fn(heard) { heard.path })
    == [
      "/v1/responses", "/v1/chat/completions", "/v1/chat/completions",
      "/v1/chat/completions",
    ]
}

/// The Responses route passes a provider's 404 on. Taken for a proxy without
/// the route, it would send whole histories there for an hour.
pub fn an_unknown_model_is_not_an_older_proxy_test() -> Nil {
  use upstream, heard <- with_proxy(fn(_) {
    #(
      404,
      plain,
      "{\"error\":{\"message\":\"no such model\",\"type\":\"not_found\"}}",
    )
  })
  let send = fn() {
    let assert Error(types.Refused(_, Some(404), "no such model")) =
      streamed(upstream, request(Some(types.StartThread))).1
    Nil
  }
  send()
  send()
  assert list.map(drain(heard), fn(heard) { heard.path })
    == ["/v1/responses", "/v1/responses"]
}

pub fn a_whole_history_over_the_limit_is_too_long_test() -> Nil {
  use upstream, heard <- with_proxy(fn(heard) {
    case field(heard, ["previous_response_id"], decode.string) {
      Ok(_) -> #(400, plain, forgotten)
      Error(_) -> #(413, plain, oversized)
    }
  })
  let #(events, outcome) =
    streamed(upstream, request(Some(types.ContinueThread("resp_1"))))
  assert outcome
    == Error(types.Refused(
      types.ContextTooLong,
      Some(413),
      "request body exceeds 1000 bytes",
    ))
  assert !list.any(events, shown)
  assert list.length(drain(heard)) == 2
}

/// Whether a person could have seen `event`.
fn shown(event: types.Event) -> Bool {
  case event {
    types.Started(_)
    | types.TextDelta(..)
    | types.ThinkingDelta(_)
    | types.CallStarted(..)
    | types.ArgumentsDelta(..) -> True
    _ -> False
  }
}

fn streamed(
  upstream: extension.Upstream,
  request: types.Request,
) -> #(List(types.Event), Result(types.Turn, types.Error)) {
  let events = process.new_subject()
  let outcome =
    upstream.stream(request, fn(event) {
      process.send(events, event)
      types.Continue
    })
  #(drain(events), outcome)
}

fn drain(subject: Subject(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(message) -> [message, ..drain(subject)]
    Error(Nil) -> []
  }
}

fn field(
  heard: Heard,
  path: List(String),
  decoder: decode.Decoder(a),
) -> Result(a, List(decode.DecodeError)) {
  decode.run(heard.body, decode.at(path, decoder))
}

fn inputs(heard: Heard) -> Int {
  let assert Ok(items) = field(heard, ["input"], decode.list(decode.dynamic))
  list.length(items)
}

fn with_proxy(
  answer: Answer,
  run: fn(extension.Upstream, Subject(Heard)) -> Nil,
) -> Nil {
  let home = scratch.directory("albedo-proxy-")
  let assert Ok(listener) =
    tcp.listen(0, [
      tcp.Binary,
      tcp.Active(False),
      tcp.Packet(tcp.HttpBin),
      tcp.Ip(tcp.loopback),
    ])
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let heard = process.new_subject()
  let server = process.spawn_unlinked(fn() { serve(listener, heard, answer) })
  use <- albedo_protect.finally(after: fn() {
    assert store.close(ledger) == Ok(Nil)
    process.kill(server)
    tcp.close(listener)
    scratch.cleanup(home)
  })
  // A bare address, as a person types it.
  let address = "http://127.0.0.1:" <> int.to_string(tcp.port(listener))
  let _ =
    scratch.write(
      home,
      "config.json",
      json.to_string(
        json.object([
          #(
            "providers",
            json.object([
              #(
                "home",
                json.object([
                  #("extension", json.string("albedo-proxy")),
                  #("baseUrl", json.string(address)),
                  #("apiKey", json.string("fixture-key")),
                  #("model", json.string("claude/opus")),
                  #("protocol", json.string("responses")),
                ]),
              ),
            ]),
          ),
        ]),
      ),
    )
  let assert Ok(upstream) =
    extension.upstream(
      [albedo_ext_albedo_proxy.extension()],
      extension.ModelContext(
        home,
        "session",
        "home",
        "albedo-proxy",
        "claude/opus",
        types.Responses,
        None,
        None,
        False,
        None,
        key_environment.empty(),
        extension.unscoped(ledger),
      ),
      None,
    )
  assert upstream.keeps_threads
  assert upstream.endpoint == address <> "/v1"
  run(upstream, heard)
}

fn serve(listener: tcp.Socket, heard: Subject(Heard), answer: Answer) -> Nil {
  let assert Ok(socket) = tcp.accept(listener)
  albedo_protect.finally(
    run: fn() {
      let assert Ok(request) = http_request.read(socket, 10_000)
      assert dict.get(request.headers, "authorization")
        == Ok("Bearer fixture-key")
      let coding = dict.get(request.headers, "content-encoding")
      let body = case coding {
        Ok("zstd") -> iolist_to_binary(zstd_decompress(request.body))
        _ -> request.body
      }
      let assert Ok(body) = json.parse_bits(body, decode.dynamic)
      let received = Heard(request.path, coding, body)
      process.send(heard, received)
      let #(status, headers, body) = answer(received)
      let _ =
        tcp.send(
          socket,
          http_request.response(status, headers, bit_array.from_string(body)),
        )
      Nil
    },
    after: fn() { tcp.close(socket) },
  )
  serve(listener, heard, answer)
}

@external(erlang, "zstd", "decompress")
fn zstd_decompress(body: BitArray) -> Dynamic

@external(erlang, "erlang", "iolist_to_binary")
fn iolist_to_binary(data: Dynamic) -> BitArray
