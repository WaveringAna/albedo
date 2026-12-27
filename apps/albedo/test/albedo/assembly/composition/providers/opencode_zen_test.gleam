//// OpenCode Zen's client identity, and the request that wears it.
////
//// The one other party that could catch a regression here is Zen's own
//// gateway, and it answers a badly shaped request with a refusal rather than
//// a test failure. So the shape it insists on — a session id of nine hex,
//// `ffe`, and fourteen base62, and an agent request whose tool list carries
//// OpenCode's own tool names — is pinned here instead. e2e/key_endpoints_test.py
//// checks the headers the daemon sends.
//// The resolve/stream regression also sends another model on the same upstream,
//// which a UI model switch that resolves a fresh upstream would miss.

import albedo/runtime/services/core_store
import albedo/support/http_request
import albedo/support/scratch
import albedo/support/store_fixture
import albedo/support/tcp
import albedo_ext_opencode_zen/client
import albedo_ext_opencode_zen/extension
import albedo_ext_opencode_zen/wire
import albedo_model as types
import albedo_openai
import albedo_protect
import albedo_sdk/extension as harness
import albedo_sdk/key_environment
import albedo_sdk/store
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleeunit/should

fn tool_names(request: types.Request) -> List(String) {
  request.tools |> list.map(fn(tool) { tool.name })
}

fn request(tools: List(types.Tool)) -> types.Request {
  types.Request("glm-5.3-flash-free", None, [], tools, None, types.defaults)
}

fn named_tool(name: String) -> types.Tool {
  // The gateway reads the name and nothing else, so any schema will do.
  types.Tool(name, "does something", json.object([]), False)
}

pub fn zen_session_and_project_ids_keep_their_bytes_test() -> Nil {
  // Zen keys its cached prefix by the session id, so a changed derivation
  // would cost every resumed session its cache. seed-244's SHA-1 and
  // seed-188's tail digest begin with a zero byte.
  client.session("") |> should.equal("ses_da39a3ee5ffez0Z2tUrLDgfRu7")
  client.session("session-1") |> should.equal("ses_96c71081cffe7bGJM3H8STcPP0")
  client.session("héllo wörld ✓ 🚀")
  |> should.equal("ses_c83508386ffe7A5pmp610xsi2t")
  client.session("seed-244") |> should.equal("ses_00bc9f79affexJJXG6HTxMVQ7X")
  client.session("seed-188") |> should.equal("ses_5c28b41dfffe0DL6jI76CGK5te")
  client.project("") |> should.equal("da39a3ee5e6b4b0d3255bfef95601890afd80709")
  client.project("héllo wörld ✓ 🚀")
  |> should.equal("c835083866b7f0f1ab18ad805568e5753862c2b0")
  client.project("seed-244")
  |> should.equal("00bc9f79aeb6346203a80a37d9bbcb3c9d593b86")
}

pub fn zen_free_tier_is_decided_by_the_model_id_test() -> Nil {
  client.free("glm-5.3-flash-free") |> should.be_true
  client.free("cat-jam-free") |> should.be_true
  client.free("deepseek-v4-pro") |> should.be_false
  client.free("glm-5.3-flash") |> should.be_false
  client.free("free") |> should.be_false
  client.free("model-Free") |> should.be_false
}

pub fn zen_free_lane_is_worn_for_a_free_model_or_a_credential_less_profile_test() -> Nil {
  // A `-free` model is the free lane whatever the profile holds.
  wire.free_lane("glm-5.3-flash-free", "sk-profile") |> should.be_true
  // `big-pickle` is served free without saying so in the id, and a profile
  // with no credential can only reach the free lane, so both take it.
  wire.free_lane("big-pickle", "") |> should.be_true
  wire.free_lane("big-pickle", "sk-profile") |> should.be_false
  wire.free_lane("claude-opus-5", "") |> should.be_true
  // A paid model on a keyed profile is albedo's own shape, not OpenCode's.
  wire.free_lane("claude-opus-5", "sk-profile") |> should.be_false
}

pub fn zen_free_lane_request_carries_opencode_s_tool_names_test() -> Nil {
  // The free lane answers an agent request only when its tool list carries the
  // names OpenCode's own agent sends. albedo's names are not among them, so
  // the quartet is appended after them.
  let shaped = wire.shape_for_free_lane(request([named_tool("python")]))
  let names = tool_names(shaped)
  ["bash", "glob", "grep", "read"]
  |> list.each(fn(name) { names |> list.contains(name) |> should.be_true })
  names |> list.first |> should.equal(Ok("python"))
}

pub fn zen_free_lane_request_adds_only_the_missing_fingerprint_tools_test() -> Nil {
  let shaped =
    wire.shape_for_free_lane(request([named_tool("bash"), named_tool("read")]))
  // The pair it already carried stays first; the rest of the quartet follows.
  tool_names(shaped) |> should.equal(["bash", "read", "glob", "grep"])
}

pub fn zen_free_lane_request_without_tools_becomes_an_agent_request_test() -> Nil {
  // A tool-free request is the utility lane, which wants OpenCode's own prompt
  // instead. albedo never sends one on a free model, and the reserved stubs
  // move it to the lane that takes any prompt.
  let shaped = wire.shape_for_free_lane(request([]))
  tool_names(shaped) |> should.equal(["bash", "glob", "grep", "read"])
}

// A UI switch resolves a new upstream; this fixture exercises a retained one.
// Only the HTTP boundary is fake. Resolution and streaming are production code.
pub fn zen_reused_upstream_selects_the_lane_for_each_sent_model_test() -> Nil {
  let home = scratch.directory("zen-lanes-")
  let assert Ok(listener) =
    tcp.listen(0, [
      tcp.Binary,
      tcp.Active(False),
      tcp.Packet(tcp.HttpBin),
      tcp.Ip(tcp.loopback),
    ])
  let url = "http://127.0.0.1:" <> int.to_string(tcp.port(listener)) <> "/v1"
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let requests = process.new_subject()
  let server = process.spawn_unlinked(fn() { serve(listener, requests) })
  use <- albedo_protect.finally(after: fn() {
    assert store.close(ledger) == Ok(Nil)
    process.kill(server)
    tcp.close(listener)
    scratch.cleanup(home)
  })
  // Whitespace is an explicitly credential-less profile, independent of
  // any OPENCODE_* key in the test runner's environment.
  let profile = fn(key) {
    json.object([
      #("extension", json.string("opencode-zen")),
      #("baseUrl", json.string(url)),
      #("apiKey", json.string(key)),
    ])
  }
  let _ =
    scratch.write(
      home,
      "config.json",
      json.to_string(
        json.object([
          #(
            "providers",
            json.object([
              #("keyed", profile("fixture-paid-key")),
              #("keyless", profile(" ")),
            ]),
          ),
        ]),
      ),
    )
  let paid = #("paid-fixture", "fixture-paid-key", [])
  let free = #("fixture-free", "public", zen_tools)
  let keyless_paid = #("paid-fixture", "public", zen_tools)
  list.each(
    [
      #("keyed", "fixture-free", [paid, free]),
      #("keyed", "paid-fixture", [free, paid]),
      #("keyless", "fixture-free", [keyless_paid, free]),
      #("keyless", "paid-fixture", [free, keyless_paid]),
    ],
    fn(lane) {
      let #(profile, resolved, sends) = lane
      let assert Ok(upstream) =
        harness.upstream(
          [extension.extension()],
          harness.ModelContext(
            home,
            "zen-lanes-session",
            profile,
            "opencode-zen",
            resolved,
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
      list.each(sends, fn(send) {
        let #(model, key, tools) = send
        let request =
          types.Request(
            ..albedo_openai.request(model, [types.User("hello")]),
            max_output_tokens: Some(1024),
          )
        let assert Ok(_) = upstream.stream(request, fn(_) { types.Continue })
        let assert Ok(sent) = process.receive(requests, 10_000)
          as "zen request not received"
        assert dict.get(sent.headers, "authorization") == Ok("Bearer " <> key)
        let assert Ok(#(sent_model, names)) =
          json.parse(http_request.text(sent), {
            use model <- decode.field("model", decode.string)
            use names <- decode.optional_field(
              "tools",
              [],
              decode.list(decode.at(["function", "name"], decode.string)),
            )
            decode.success(#(model, names))
          })
        assert sent_model == model
        assert names == tools
      })
    },
  )
}

const zen_tools = ["bash", "glob", "grep", "read"]

/// Reports each request to `requests` and answers it with a one-word
/// completion stream.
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
