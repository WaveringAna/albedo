//// Request codings a profile opts into, over loopback servers: what gets
//// coded and what stays plain.

import albedo/records/history/conversation
import albedo/records/storage/sessions/family
import albedo/runtime/services/core_store
import albedo/support/http_request
import albedo/support/scratch
import albedo/support/store_fixture
import albedo/support/tcp
import albedo_ext_anthropic_api/extension as anthropic_api
import albedo_ext_openai/extension as openai
import albedo_model as types
import albedo_openai
import albedo_protect
import albedo_sdk/extension as harness
import albedo_sdk/key_environment
import albedo_sdk/session_info
import albedo_sdk/store
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/option.{None, Some}
import gleam/string

const session_id = "01a23815-450d-7b3d-b9bc-5aa22fe88afb"

/// A whole 2x3 PNG.
const png = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAIAAAA2iEnWAAAAAElFTkSuQmCC"

const messages_stream =
  "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"type\":\"message\",\"role\":\"assistant\",\"content\":[],\"model\":\"m\",\"stop_reason\":null,\"usage\":{\"input_tokens\":1,\"output_tokens\":0}}}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\nevent: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"

const chat_stream =
  "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"

const exhausted =
  "{\"error\":{\"message\":\"Account billing exhausted.\",\"code\":\"Throttling.AllocationQuota\"}}"

pub fn an_anthropic_api_profile_codes_only_its_model_requests_test() -> Nil {
  use home, ledger <- fixture("anthropic-api-coding-", "anthropic-api")
  use url, requests <- server(fn(path) {
    case path {
      "/v1/messages/count_tokens" -> #(
        200,
        "application/json",
        "{\"input_tokens\":42}",
      )
      "/v1/files" -> #(200, "application/json", "{\"id\":\"file_gw\"}")
      _ -> #(200, "text/event-stream", messages_stream)
    }
  })
  write_config(home, [
    #(
      "coded",
      anthropic_profile(url, [
        #("requestEncodings", json.object([#(url <> "/", json.string("gzip"))])),
      ]),
    ),
    #(
      "labelled",
      anthropic_profile(url, [
        #("requestEncodings", json.object([#(url, json.string("gzip"))])),
        #(
          "headers",
          json.object([#("Content-Encoding", json.string("identity"))]),
        ),
      ]),
    ),
    #(
      "uploading",
      anthropic_profile(url, [
        #("requestEncodings", json.object([#(url, json.string("gzip"))])),
        #("uploadImages", json.bool(True)),
      ]),
    ),
  ])
  let request =
    types.Request(
      ..albedo_openai.request("claude-opus-5-5", [types.User("hello")]),
      max_output_tokens: Some(1024),
    )
  let assert Ok(image) =
    types.stored_image(
      "image/png",
      "stored-png",
      string.length(png),
      fn() { Ok(png) },
      2,
      3,
      67,
    )
  let picture =
    types.Request(
      ..albedo_openai.request("claude-opus-5-5", [
        types.UserImage("look", [image]),
      ]),
      max_output_tokens: Some(1024),
    )
  let coded = upstream(home, ledger, "coded", "anthropic-api")

  let assert Ok(_) = coded.stream(request, fn(_) { types.Continue })
  let assert Ok(sent) = process.receive(requests, 10_000)
  assert sent.path == "/v1/messages"
  assert dict.get(sent.headers, "content-encoding") == Ok("gzip")
  assert dict.get(sent.headers, "content-type") == Ok("application/json")
  assert string.contains(text(gunzip(sent.body)), "\"hello\"")

  let assert Some(count) = coded.count
  let assert Ok(42) = count(request)
  let assert Ok(counted) = process.receive(requests, 10_000)
  assert counted.path == "/v1/messages/count_tokens"
  assert dict.get(counted.headers, "content-encoding") == Error(Nil)
  assert string.contains(http_request.text(counted), "\"hello\"")

  // A stored picture is a deferred part and keeps the body plain.
  let assert Ok(_) = coded.stream(picture, fn(_) { types.Continue })
  let assert Ok(inline) = process.receive(requests, 10_000)
  assert inline.path == "/v1/messages"
  assert dict.get(inline.headers, "content-encoding") == Error(Nil)
  assert string.contains(http_request.text(inline), png)

  let labelled = upstream(home, ledger, "labelled", "anthropic-api")
  let assert Ok(_) = labelled.stream(request, fn(_) { types.Continue })
  let assert Ok(plain) = process.receive(requests, 10_000)
  assert dict.get(plain.headers, "content-encoding") == Ok("identity")
  assert string.contains(http_request.text(plain), "\"hello\"")

  let uploading = upstream(home, ledger, "uploading", "anthropic-api")
  let assert Ok(_) = uploading.stream(picture, fn(_) { types.Continue })
  let assert Ok(upload) = process.receive(requests, 10_000)
  assert upload.path == "/v1/files"
  assert dict.get(upload.headers, "content-encoding") == Error(Nil)
  let assert Ok(by_id) = process.receive(requests, 10_000)
  assert by_id.path == "/v1/messages"
  assert dict.get(by_id.headers, "content-encoding") == Ok("gzip")
  assert string.contains(text(gunzip(by_id.body)), "file_gw")
}

pub fn a_rotation_codes_only_for_the_base_url_that_opted_in_test() -> Nil {
  use home, ledger <- fixture("openai-coding-rotation-", "openai")
  use first, first_requests <- server(fn(_) {
    #(429, "application/json", exhausted)
  })
  use second, second_requests <- server(fn(_) {
    #(200, "text/event-stream", chat_stream)
  })
  let _ =
    scratch.write(
      home,
      "creds.json",
      json.to_string(
        json.object([
          #(
            "accounts",
            json.object([
              #(
                "openai",
                json.array(
                  [#("one", first, True), #("two", second, False)],
                  fn(account) {
                    json.object([
                      #("type", json.string("key")),
                      #("_albedo_account_id", json.string(account.0)),
                      #("apiKey", json.string("sk-" <> account.0)),
                      #("endpoint", json.string(account.1)),
                      #("label", json.string(account.0)),
                      #("selected", json.bool(account.2)),
                    ])
                  },
                ),
              ),
            ]),
          ),
        ]),
      ),
    )
  write_config(home, [
    #(
      "rotating",
      json.object([
        #("extension", json.string("openai")),
        #("accountIds", json.array(["one", "two"], json.string)),
        #("model", json.string("gpt-5")),
        #("protocol", json.string("chat_completions")),
        #("requestEncodings", json.object([#(first, json.string("zstd"))])),
      ]),
    ),
  ])
  let rotating = upstream(home, ledger, "rotating", "openai")
  let request =
    types.Request(
      ..albedo_openai.request("gpt-5", [types.User("hello")]),
      max_output_tokens: Some(1024),
    )
  let assert Ok(_) = rotating.stream(request, fn(_) { types.Continue })
  let assert Ok(coded) = process.receive(first_requests, 10_000)
  assert dict.get(coded.headers, "content-encoding") == Ok("zstd")
  assert dict.get(coded.headers, "authorization") == Ok("Bearer sk-one")
  let assert Ok(plain) = process.receive(second_requests, 10_000)
  assert dict.get(plain.headers, "content-encoding") == Error(Nil)
  assert dict.get(plain.headers, "authorization") == Ok("Bearer sk-two")
  assert unzstd(coded.body) == plain.body
}

pub fn a_coding_named_twice_or_unknown_refuses_the_profile_test() -> Nil {
  use home, ledger <- fixture("openai-coding-refused-", "openai")
  let url = "http://127.0.0.1:1/v1"
  let refusal = fn(encodings) {
    write_config(home, [
      #(
        "gateway",
        json.object([
          #("extension", json.string("openai")),
          #("baseUrl", json.string(url)),
          #("apiKey", json.string("sk-test")),
          #("model", json.string("gpt-5")),
          #("protocol", json.string("chat_completions")),
          #("requestEncodings", json.object(encodings)),
        ]),
      ),
    ])
    let assert Error(reason) = resolve(home, ledger, "gateway", "openai")
    reason
  }
  assert string.contains(
    refusal([#(url, json.string("zstd")), #(url <> "/", json.string("gzip"))]),
    "twice",
  )
  assert string.contains(
    refusal([#(url, json.string("br"))]),
    "takes zstd or gzip",
  )
}

fn anthropic_profile(
  url: String,
  extra: List(#(String, json.Json)),
) -> json.Json {
  json.object([
    #("extension", json.string("anthropic-api")),
    #("baseUrl", json.string(url)),
    #("apiKey", json.string("sk-test")),
    #("model", json.string("claude-opus-5-5")),
    ..extra
  ])
}

fn write_config(home: String, profiles: List(#(String, json.Json))) -> Nil {
  let _ =
    scratch.write(
      home,
      "config.json",
      json.to_string(json.object([#("providers", json.object(profiles))])),
    )
  Nil
}

fn fixture(
  prefix: String,
  provider: String,
  run: fn(String, store.Store) -> Nil,
) -> Nil {
  let home = scratch.directory(prefix)
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = family.initialise(ledger)
  let assert Ok(_) =
    conversation.create(
      ledger,
      session_info.Info(
        session_id,
        "new session",
        "/tmp",
        provider,
        "m",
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
  run(home, ledger)
}

fn resolve(
  home: String,
  ledger: store.Store,
  profile: String,
  provider: String,
) -> Result(harness.Upstream, String) {
  let model = case provider {
    "openai" -> "gpt-5"
    _ -> "claude-opus-5-5"
  }
  harness.upstream(
    [openai.extension(), anthropic_api.extension()],
    harness.ModelContext(
      home,
      session_id,
      profile,
      provider,
      model,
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

fn upstream(
  home: String,
  ledger: store.Store,
  profile: String,
  provider: String,
) -> harness.Upstream {
  let assert Ok(upstream) = resolve(home, ledger, profile, provider)
  upstream
}

/// Serves `answer`'s reply for each request path and records each request.
fn server(
  answer: fn(String) -> #(Int, String, String),
  run: fn(String, Subject(http_request.Request)) -> Nil,
) -> Nil {
  let assert Ok(listener) =
    tcp.listen(0, [
      tcp.Binary,
      tcp.Active(False),
      tcp.Packet(tcp.HttpBin),
      tcp.Ip(tcp.loopback),
    ])
  let url = "http://127.0.0.1:" <> int.to_string(tcp.port(listener)) <> "/v1"
  let requests = process.new_subject()
  let pid = process.spawn_unlinked(fn() { serve(listener, requests, answer) })
  use <- albedo_protect.finally(after: fn() {
    process.kill(pid)
    tcp.close(listener)
  })
  run(url, requests)
}

fn serve(
  listener: tcp.Socket,
  requests: Subject(http_request.Request),
  answer: fn(String) -> #(Int, String, String),
) -> Nil {
  let assert Ok(socket) = tcp.accept(listener)
  albedo_protect.finally(
    run: fn() {
      let assert Ok(request) = http_request.read(socket, 10_000)
      process.send(requests, request)
      let #(status, kind, body) = answer(request.path)
      let _ =
        tcp.send(
          socket,
          http_request.response(status, [#("content-type", kind)], <<
            body:utf8,
          >>),
        )
      Nil
    },
    after: fn() { tcp.close(socket) },
  )
  serve(listener, requests, answer)
}

fn text(bytes: BitArray) -> String {
  let assert Ok(text) = bit_array.to_string(bytes)
  text
}

@external(erlang, "zlib", "gunzip")
fn gunzip(bytes: BitArray) -> BitArray

fn unzstd(bytes: BitArray) -> BitArray {
  iolist_to_binary(zstd_decompress(bytes))
}

@external(erlang, "zstd", "decompress")
fn zstd_decompress(bytes: BitArray) -> Dynamic

@external(erlang, "erlang", "iolist_to_binary")
fn iolist_to_binary(data: Dynamic) -> BitArray
