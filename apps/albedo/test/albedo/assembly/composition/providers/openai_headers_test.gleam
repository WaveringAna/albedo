//// Per-profile headers on the generic OpenAI extension over a real store and
//// loopback HTTP server: verifies `{session_id}` and `{session_name}`
//// substitution on the wire, that `{session_name}` follows a session rename
//// across requests on the same upstream, that an unnamed session substitutes
//// `""`, and that control characters in a session name are dropped.

import albedo/generated/sql/records/history/conversation_sql
import albedo/records/history/conversation
import albedo/records/storage/sessions/family
import albedo/runtime/services/core_store
import albedo/support/http_request
import albedo/support/scratch
import albedo/support/store_fixture
import albedo/support/tcp
import albedo_ext_openai/extension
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

pub fn openai_profile_headers_substitute_and_follow_rename_on_the_wire_test() -> Nil {
  let home = scratch.directory("openai-headers-")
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
        "gateway",
        "gpt-5",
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
                  #("extension", json.string("openai")),
                  #("baseUrl", json.string(url)),
                  #("apiKey", json.string("sk-test")),
                  #("model", json.string("gpt-5")),
                  #("protocol", json.string("chat_completions")),
                  #(
                    "headers",
                    json.object([
                      #("x-gateway-session-id", json.string("{session_id}")),
                      #("x-gateway-tags", json.string("albedo,{session_name}")),
                      #("x-session-name", json.string("{session_name}")),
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
        "openai",
        "gpt-5",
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
      ..albedo_openai.request("gpt-5", [types.User("hello")]),
      max_output_tokens: Some(1024),
    )

  // Request 1: unnamed session substitutes `""` and omits `x-session-name`.
  let assert Ok(_) = upstream.stream(request, fn(_) { types.Continue })
  let assert Ok(first) = process.receive(requests, 10_000)
    as "first request not received"
  assert dict.get(first.headers, "x-gateway-session-id") == Ok(session_id)
  assert dict.get(first.headers, "x-gateway-tags") == Ok("albedo,")
  assert dict.get(first.headers, "x-session-name") == Error(Nil)

  // Rename the session in the store and send a second request on the same
  // resolved upstream to confirm per-request lookup follows the rename.
  let assert Ok(Nil) =
    store.writing(ledger, fn(db) {
      conversation_sql.set_created_session_name(
        db:,
        name: Some("fix upload tests"),
        id: session_id,
      )
    })
  let assert Ok(_) = upstream.stream(request, fn(_) { types.Continue })
  let assert Ok(second) = process.receive(requests, 10_000)
    as "second request not received"
  assert dict.get(second.headers, "x-gateway-session-id") == Ok(session_id)
  assert dict.get(second.headers, "x-gateway-tags")
    == Ok("albedo,fix upload tests")
  assert dict.get(second.headers, "x-session-name") == Ok("fix upload tests")

  // Control characters in a stored session name are stripped rather than
  // injected into the HTTP request.
  let assert Ok(Nil) =
    store.writing(ledger, fn(db) {
      conversation_sql.set_created_session_name(
        db:,
        name: Some("work\r\nx-injected: evil"),
        id: session_id,
      )
    })
  let assert Ok(_) = upstream.stream(request, fn(_) { types.Continue })
  let assert Ok(third) = process.receive(requests, 10_000)
    as "third request not received"
  assert dict.get(third.headers, "x-gateway-tags")
    == Ok("albedo,workx-injected: evil")
  assert dict.get(third.headers, "x-injected") == Error(Nil)
}

pub fn openai_profile_rejects_invalid_headers_at_resolve_test() -> Nil {
  let home = scratch.directory("openai-headers-invalid-")
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  use <- albedo_protect.finally(after: fn() {
    assert store.close(ledger) == Ok(Nil)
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
                  #("extension", json.string("openai")),
                  #("baseUrl", json.string("http://127.0.0.1:1/v1")),
                  #("apiKey", json.string("sk-test")),
                  #("model", json.string("gpt-5")),
                  #("protocol", json.string("chat_completions")),
                  #(
                    "headers",
                    json.object([#("x-bad", json.string("{not_a_field}"))]),
                  ),
                ]),
              ),
            ]),
          ),
        ]),
      ),
    )
  let assert Error(reason) =
    harness.upstream(
      [extension.extension()],
      harness.ModelContext(
        home,
        "sess-1",
        "gateway",
        "openai",
        "gpt-5",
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
  assert reason == "unknown header placeholder in config.json: {not_a_field}"
}

fn serve(listener: tcp.Socket, requests: Subject(http_request.Request)) -> Nil {
  let assert Ok(socket) = tcp.accept(listener)
  albedo_protect.finally(
    run: fn() {
      let assert Ok(request) = http_request.read(socket, 10_000)
      assert request.method == "POST"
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
  serve(listener, requests)
}
