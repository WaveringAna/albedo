//// Per-profile `headers` on the Anthropic API extension over a loopback HTTP
//// server: verifies `{session_id}` and `{session_name}` substitution on
//// `/messages`, that `{session_name}` follows a session rename, and that
//// `/messages/count_tokens` carries the same expanded headers.

import albedo/generated/sql/records/history/conversation_sql
import albedo/records/history/conversation
import albedo/records/storage/sessions/family
import albedo/runtime/services/core_store
import albedo/support/http_request
import albedo/support/scratch
import albedo/support/store_fixture
import albedo/support/tcp
import albedo_ext_anthropic_api/extension
import albedo_model as types
import albedo_openai
import albedo_protect
import albedo_sdk/extension as harness
import albedo_sdk/key_environment
import albedo_sdk/session_info
import albedo_sdk/store
import gleam/dict
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/option.{None, Some}
import gleam/string

/// A whole 2x3 PNG.
const png = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAIAAAA2iEnWAAAAAElFTkSuQmCC"

const stream =
  "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"type\":\"message\",\"role\":\"assistant\",\"content\":[],\"model\":\"m\",\"stop_reason\":null,\"usage\":{\"input_tokens\":1,\"output_tokens\":0}}}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\nevent: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"

pub fn anthropic_api_profile_headers_substitute_on_messages_and_count_test() -> Nil {
  let home = scratch.directory("anthropic-api-headers-")
  let assert Ok(listener) =
    tcp.listen(0, [
      tcp.Binary,
      tcp.Active(False),
      tcp.Packet(tcp.HttpBin),
      tcp.Ip(tcp.loopback),
    ])
  let url = "http://127.0.0.1:" <> int.to_string(tcp.port(listener)) <> "/v1"
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = family.initialise(ledger)
  let session_id = "01a23815-450d-7b3d-b9bc-5aa22fe88afb"
  let assert Ok(_) =
    conversation.create(
      ledger,
      session_info.Info(
        session_id,
        "new session",
        "/tmp",
        "anthropic-api",
        "claude-opus-5-5",
        types.ChatCompletions,
        session_info.Idle,
        None,
        None,
        None,
        False,
        None,
        None,
        None,
      ),
    )
  let requests = process.new_subject()
  let server = process.spawn_unlinked(fn() { serve(listener, requests) })
  use <- albedo_protect.finally(after: fn() {
    assert store.close(ledger) == Ok(Nil)
    process.kill(server)
    tcp.close(listener)
    scratch.cleanup(home)
  })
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
                "gateway",
                json.object([
                  #("extension", json.string("anthropic-api")),
                  #("baseUrl", json.string(url)),
                  #("apiKey", json.string("sk-test")),
                  #("model", json.string("claude-opus-5-5")),
                  #("uploadImages", json.bool(True)),
                  #(
                    "headers",
                    json.object([
                      #("x-edgee-session-id", json.string("{session_id}")),
                      #("x-edgee-tags", json.string("albedo,{session_name}")),
                      #("x-edgee-name", json.string("{session_name}")),
                    ]),
                  ),
                ]),
              ),
            ]),
          ),
        ]),
      ),
    )
  let assert Ok(upstream) =
    harness.upstream(
      [extension.extension()],
      harness.ModelContext(
        home,
        session_id,
        "gateway",
        "anthropic-api",
        "claude-opus-5-5",
        types.ChatCompletions,
        None,
        None,
        False,
        None,
        key_environment.empty(),
        harness.unscoped(ledger),
      ),
      None,
    )
  let request =
    types.Request(
      ..albedo_openai.request("claude-opus-5-5", [types.User("hello")]),
      max_output_tokens: Some(1024),
    )

  // A Messages request: the unnamed session substitutes `""` for
  // `{session_name}` and the header left empty is omitted.
  let assert Ok(_) = upstream.stream(request, fn(_) { types.Continue })
  let assert Ok(first) = process.receive(requests, 10_000)
  assert first.path == "/v1/messages"
  assert dict.get(first.headers, "anthropic-version") == Ok("2023-06-01")
  assert dict.get(first.headers, "x-edgee-session-id") == Ok(session_id)
  assert dict.get(first.headers, "x-edgee-tags") == Ok("albedo,")
  assert dict.get(first.headers, "x-edgee-name") == Error(Nil)

  // The count endpoint carries the same expanded headers, and follows a
  // rename made in the store since the upstream resolved.
  let assert Ok(Nil) =
    store.writing(ledger, fn(db) {
      conversation_sql.set_created_session_name(
        db:,
        name: Some("fix upload tests"),
        id: session_id,
      )
    })
  let assert Some(count) = upstream.count
  let assert Ok(42) = count(request)
  let assert Ok(counted) = process.receive(requests, 10_000)
  assert counted.path == "/v1/messages/count_tokens"
  assert dict.get(counted.headers, "anthropic-version") == Ok("2023-06-01")
  assert dict.get(counted.headers, "x-edgee-session-id") == Ok(session_id)
  assert dict.get(counted.headers, "x-edgee-tags")
    == Ok("albedo,fix upload tests")
  assert dict.get(counted.headers, "x-edgee-name") == Ok("fix upload tests")

  // A later Messages request sees the same renamed session.
  let assert Ok(_) = upstream.stream(request, fn(_) { types.Continue })
  let assert Ok(second) = process.receive(requests, 10_000)
  assert second.path == "/v1/messages"
  assert dict.get(second.headers, "x-edgee-tags")
    == Ok("albedo,fix upload tests")

  // A threaded Messages request keeps its beta beside the profile's headers.
  let threaded =
    types.Request(
      ..request,
      options: types.Options(..request.options, thread: Some(types.StartThread)),
    )
  let assert Ok(_) = upstream.stream(threaded, fn(_) { types.Continue })
  let assert Ok(third) = process.receive(requests, 10_000)
  assert third.path == "/v1/messages"
  assert dict.get(third.headers, "anthropic-version") == Ok("2023-06-01")
  assert dict.get(third.headers, "anthropic-beta")
    == Ok("message-threads-2026-08-12")
  assert dict.get(third.headers, "x-edgee-session-id") == Ok(session_id)
  assert dict.get(third.headers, "x-edgee-tags")
    == Ok("albedo,fix upload tests")

  // A Files API upload carries the profile's headers too.
  let assert Ok(image) = types.image("image/png", png, 2, 3, 67)
  let image_request =
    types.Request(
      ..albedo_openai.request("claude-opus-5-5", [
        types.UserImage("look", [image]),
      ]),
      max_output_tokens: Some(1024),
    )
  let assert Ok(_) = upstream.stream(image_request, fn(_) { types.Continue })
  let assert Ok(upload) = process.receive(requests, 10_000)
  assert upload.path == "/v1/files"
  assert dict.get(upload.headers, "x-edgee-session-id") == Ok(session_id)
  assert dict.get(upload.headers, "x-edgee-tags")
    == Ok("albedo,fix upload tests")
  let assert Ok(with_file) = process.receive(requests, 10_000)
  assert with_file.path == "/v1/messages"
}

pub fn anthropic_api_profile_headers_reject_at_resolve_test() -> Nil {
  let home = scratch.directory("anthropic-api-headers-reject-")
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = family.initialise(ledger)
  let session_id = "01a23815-450d-7b3d-b9bc-5aa22fe88afb"
  let assert Ok(_) =
    conversation.create(
      ledger,
      session_info.Info(
        session_id,
        "new session",
        "/tmp",
        "anthropic-api",
        "claude-opus-5-5",
        types.ChatCompletions,
        session_info.Idle,
        None,
        None,
        None,
        False,
        None,
        None,
        None,
      ),
    )
  use <- albedo_protect.finally(after: fn() {
    assert store.close(ledger) == Ok(Nil)
    scratch.cleanup(home)
  })
  let assert Error(version) =
    upstream_with_headers(home, session_id, ledger, [
      #("anthropic-version", json.string("2024-01-01")),
    ])
  assert string.contains(version, "reserved header name")
  let assert Error(beta) =
    upstream_with_headers(home, session_id, ledger, [
      #("anthropic-beta", json.string("custom-beta")),
    ])
  assert string.contains(beta, "reserved header name")
  let assert Error(unknown) =
    upstream_with_headers(home, session_id, ledger, [
      #("x-edgee-tags", json.string("albedo,{unknown}")),
    ])
  assert string.contains(unknown, "unknown header placeholder")
  Nil
}

fn upstream_with_headers(
  home: String,
  session_id: String,
  ledger: store.Store,
  extra_headers: List(#(String, json.Json)),
) -> Result(harness.Upstream, String) {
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
                "gateway",
                json.object([
                  #("extension", json.string("anthropic-api")),
                  #("baseUrl", json.string("https://gateway.example/v1")),
                  #("apiKey", json.string("sk-test")),
                  #("model", json.string("claude-opus-5-5")),
                  #("headers", json.object(extra_headers)),
                ]),
              ),
            ]),
          ),
        ]),
      ),
    )
  harness.upstream(
    [extension.extension()],
    harness.ModelContext(
      home,
      session_id,
      "gateway",
      "anthropic-api",
      "claude-opus-5-5",
      types.ChatCompletions,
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

/// Answers each connection's one request: a count for
/// `/messages/count_tokens`, a finished stream for Messages.
fn serve(listener: tcp.Socket, requests: Subject(http_request.Request)) -> Nil {
  let assert Ok(socket) = tcp.accept(listener)
  albedo_protect.finally(
    run: fn() {
      let assert Ok(request) = http_request.read(socket, 10_000)
      let #(kind, body) = case request.path {
        "/v1/files" -> #("application/json", "{\"id\":\"file_gw\"}")
        "/v1/messages/count_tokens" -> #(
          "application/json",
          "{\"input_tokens\":42}",
        )
        _ -> #("text/event-stream", stream)
      }
      process.send(requests, request)
      let _ =
        tcp.send(
          socket,
          http_request.response(200, [#("content-type", kind)], <<body:utf8>>),
        )
      Nil
    },
    after: fn() { tcp.close(socket) },
  )
  serve(listener, requests)
}
