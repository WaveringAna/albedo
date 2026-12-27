//// Keyless OpenAI-compatible profiles over a real loopback HTTP server:
//// verifies that an unbound custom endpoint resolves with no creds.json,
//// omits the Authorization header on Chat Completions, Responses, and token
//// counting, reports no account label, and explains a 401 accurately.

import albedo/runtime/services/core_store
import albedo/support/http_request
import albedo/support/scratch
import albedo/support/store_fixture
import albedo/support/tcp
import albedo_ext_openai/extension
import albedo_file
import albedo_model as types
import albedo_openai
import albedo_protect
import albedo_sdk/extension as harness
import albedo_sdk/key_environment
import albedo_sdk/store
import gleam/dict
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/option.{None, Some}

pub fn keyless_profile_omits_authorization_on_chat_completions_test() -> Nil {
  let home = scratch.directory("openai-keyless-chat-")
  let listener = listen_loopback()
  let url = "http://127.0.0.1:" <> int.to_string(tcp.port(listener)) <> "/v1"
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let requests = process.new_subject()
  let server = process.spawn_unlinked(fn() { serve_chat(listener, requests) })
  use <- albedo_protect.finally(after: fn() {
    assert store.close(ledger) == Ok(Nil)
    process.kill(server)
    tcp.close(listener)
    scratch.cleanup(home)
  })
  write_profile(home, "lavaridge", url, "chat_completions", None)
  let assert Ok(upstream) =
    resolve_profile(home, ledger, "lavaridge", types.ChatCompletions)
  assert upstream.account() == None
  let request =
    types.Request(
      ..albedo_openai.request("Qwen4-35B-A3B-Gufo", [types.User("hello")]),
      max_output_tokens: Some(128),
    )
  let assert Ok(turn) = upstream.stream(request, fn(_) { types.Continue })
  assert turn.finish == types.Complete
  let assert Ok(received) = process.receive(requests, 10_000)
    as "chat request not received"
  assert dict.get(received.headers, "authorization") == Error(Nil)
  assert dict.get(received.headers, "user-agent") == Ok("albedo")
  assert dict.get(received.headers, "session-id") == Ok("sess-keyless")
  assert !albedo_file.is_file(albedo_file.join(home, "creds.json"))
}

pub fn keyless_profile_omits_authorization_on_responses_and_count_test() -> Nil {
  let home = scratch.directory("openai-keyless-responses-")
  let listener = listen_loopback()
  let url = "http://127.0.0.1:" <> int.to_string(tcp.port(listener)) <> "/v1"
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let requests = process.new_subject()
  let server =
    process.spawn_unlinked(fn() {
      serve_responses_and_count(listener, requests)
    })
  use <- albedo_protect.finally(after: fn() {
    assert store.close(ledger) == Ok(Nil)
    process.kill(server)
    tcp.close(listener)
    scratch.cleanup(home)
  })
  write_profile(home, "local", url, "responses", None)
  let assert Ok(upstream) =
    resolve_profile(home, ledger, "local", types.Responses)
  let request = albedo_openai.request("local-model", [types.User("hello")])
  let assert Some(count) = upstream.count
  let assert Ok(tokens) = count(request)
  assert tokens == 42
  let assert Ok(count_req) = process.receive(requests, 10_000)
    as "count request not received"
  assert count_req.path == "/v1/responses/input_tokens"
  assert dict.get(count_req.headers, "authorization") == Error(Nil)

  let assert Ok(turn) = upstream.stream(request, fn(_) { types.Continue })
  assert turn.finish == types.Complete
  let assert Ok(stream_req) = process.receive(requests, 10_000)
    as "responses request not received"
  assert stream_req.path == "/v1/responses"
  assert dict.get(stream_req.headers, "authorization") == Error(Nil)
}

pub fn keyless_401_explains_missing_key_while_keyed_explains_rejection_test() -> Nil {
  let home = scratch.directory("openai-keyless-401-")
  let listener = listen_loopback()
  let url = "http://127.0.0.1:" <> int.to_string(tcp.port(listener)) <> "/v1"
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let server = process.spawn_unlinked(fn() { serve_unauthorized(listener) })
  use <- albedo_protect.finally(after: fn() {
    assert store.close(ledger) == Ok(Nil)
    process.kill(server)
    tcp.close(listener)
    scratch.cleanup(home)
  })
  write_profile(home, "keyless", url, "chat_completions", None)
  let assert Ok(keyless) =
    resolve_profile(home, ledger, "keyless", types.ChatCompletions)
  let request = albedo_openai.request("m", [types.User("hello")])
  let assert Error(err) = keyless.stream(request, fn(_) { types.Continue })
  assert keyless.explain(err)
    == Some("This endpoint requires an API key; add a key in /login")

  write_profile(home, "keyed", url, "chat_completions", Some("sk-bad"))
  let assert Ok(keyed) =
    resolve_profile(home, ledger, "keyed", types.ChatCompletions)
  let assert Error(err) = keyed.stream(request, fn(_) { types.Continue })
  assert keyed.explain(err)
    == Some("The provider rejected this API key; update it in /login")
}

fn listen_loopback() -> tcp.Socket {
  let assert Ok(listener) =
    tcp.listen(0, [
      tcp.Binary,
      tcp.Active(False),
      tcp.Packet(tcp.HttpBin),
      tcp.Ip(tcp.loopback),
    ])
  listener
}

fn write_profile(
  home: String,
  name: String,
  url: String,
  protocol: String,
  api_key: option.Option(String),
) -> Nil {
  let fields = [
    #("extension", json.string("openai")),
    #("baseUrl", json.string(url)),
    #("model", json.string("m")),
    #("protocol", json.string(protocol)),
  ]
  let fields = case api_key {
    Some(key) -> [#("apiKey", json.string(key)), ..fields]
    None -> fields
  }
  let _ =
    scratch.write(
      home,
      "config.json",
      json.to_string(
        json.object([
          #("providers", json.object([#(name, json.object(fields))])),
        ]),
      ),
    )
  Nil
}

fn resolve_profile(
  home: String,
  ledger: store.Store,
  name: String,
  protocol: types.Protocol,
) -> Result(harness.Upstream, String) {
  harness.upstream(
    [extension.extension()],
    harness.ModelContext(
      home,
      "sess-keyless",
      name,
      "openai",
      "m",
      protocol,
      None,
      None,
      False,
      None,
      key_environment.empty(),
      harness.unscoped(ledger),
    ),
    None,
  )
}

fn serve_chat(
  listener: tcp.Socket,
  requests: Subject(http_request.Request),
) -> Nil {
  let assert Ok(socket) = tcp.accept(listener)
  albedo_protect.finally(
    run: fn() {
      let assert Ok(request) = http_request.read(socket, 10_000)
      process.send(requests, request)
      let _ =
        tcp.send(
          socket,
          http_request.response(200, [#("content-type", "text/event-stream")], <<
            "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n",
          >>),
        )
      Nil
    },
    after: fn() { tcp.close(socket) },
  )
  serve_chat(listener, requests)
}

fn serve_responses_and_count(
  listener: tcp.Socket,
  requests: Subject(http_request.Request),
) -> Nil {
  let assert Ok(socket) = tcp.accept(listener)
  albedo_protect.finally(
    run: fn() {
      let assert Ok(request) = http_request.read(socket, 10_000)
      process.send(requests, request)
      let reply = case request.path {
        "/v1/responses/input_tokens" ->
          http_request.response(200, [#("content-type", "application/json")], <<
            "{\"input_tokens\":42}",
          >>)
        _ ->
          http_request.response(200, [#("content-type", "text/event-stream")], <<
            "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"status\":\"completed\",\"output\":[]}}\n\n",
          >>)
      }
      let _ = tcp.send(socket, reply)
      Nil
    },
    after: fn() { tcp.close(socket) },
  )
  serve_responses_and_count(listener, requests)
}

fn serve_unauthorized(listener: tcp.Socket) -> Nil {
  let assert Ok(socket) = tcp.accept(listener)
  albedo_protect.finally(
    run: fn() {
      let assert Ok(_) = http_request.read(socket, 10_000)
      let _ =
        tcp.send(
          socket,
          http_request.response(401, [#("content-type", "application/json")], <<
            "{\"error\":{\"message\":\"missing api key\"}}",
          >>),
        )
      Nil
    },
    after: fn() { tcp.close(socket) },
  )
  serve_unauthorized(listener)
}
