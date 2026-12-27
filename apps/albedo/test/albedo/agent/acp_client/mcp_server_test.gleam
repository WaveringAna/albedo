//// The MCP messages an agent sends albedo's server, in the shapes `agy acp`
//// 1.5.30 sent them, and what each is answered with.

import albedo/agent/acp_client/bridge
import albedo/agent/acp_client/mcp_server.{Accepted, Body}
import gleam/dynamic/decode
import gleam/json
import gleam/string

fn body(reply: mcp_server.Reply) -> String {
  let assert Body(text) = reply
  text
}

pub fn a_client_opens_lists_and_is_refused_what_is_not_served_test() -> Nil {
  let opened =
    mcp_server.answer(
      "t",
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"clientInfo\":{\"name\":\"antigravity-client\",\"version\":\"v1.0.0\"},\"protocolVersion\":\"2025-11-25\",\"capabilities\":{}}}",
    )
    |> body
  assert json.parse(
      opened,
      decode.at(["result", "protocolVersion"], decode.string),
    )
    == Ok("2025-11-25")
  assert json.parse(
      opened,
      decode.at(["result", "serverInfo", "name"], decode.string),
    )
    == Ok("albedo")

  assert mcp_server.answer(
      "t",
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\",\"params\":{}}",
    )
    == Accepted

  let listed =
    mcp_server.answer(
      "t",
      "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{}}",
    )
    |> body
  assert json.parse(
      listed,
      decode.at(
        ["result", "tools"],
        decode.list(decode.at(["name"], decode.string)),
      ),
    )
    == Ok(["python"])
  assert json.parse(
      listed,
      decode.at(
        ["result", "tools"],
        decode.list(decode.at(
          ["inputSchema", "required"],
          decode.list(decode.string),
        )),
      ),
    )
    == Ok([["code"]])

  // The probe a newer client sends first: refused, so it falls back.
  let probed =
    mcp_server.answer(
      "t",
      "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"server/discover\",\"params\":{}}",
    )
    |> body
  assert json.parse(probed, decode.at(["error", "code"], decode.int))
    == Ok(-32_601)
  assert json.parse(
      body(mcp_server.answer("t", "nonsense")),
      decode.at(["error", "code"], decode.int),
    )
    == Ok(-32_700)
}

pub fn a_call_runs_for_the_turn_that_serves_the_token_test() -> Nil {
  let call =
    "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"_meta\":{\"progressToken\":\"p:4\"},\"name\":\"python\",\"arguments\":{\"code\":\"print(6*7)\"}}}"
  let text = fn(reply: String) {
    json.parse(
      reply,
      decode.at(
        ["result", "content"],
        decode.list(decode.at(["text"], decode.string)),
      ),
    )
  }
  let failed = fn(reply: String) {
    json.parse(reply, decode.at(["result", "isError"], decode.bool))
  }

  // Before a turn serves the token the call is an error result, not a hang.
  let early = body(mcp_server.answer("mcp-test", call))
  assert failed(early) == Ok(True)

  bridge.serve("mcp-test", fn(arguments) {
    bridge.Answered(bridge.Served("ran " <> arguments, []))
  })
  let ran = body(mcp_server.answer("mcp-test", call))
  assert failed(ran) == Ok(False)
  assert text(ran) == Ok(["ran {\"code\":\"print(6*7)\"}"])
  assert json.parse(ran, decode.at(["id"], decode.int)) == Ok(4)

  bridge.serve("mcp-test", fn(_) { bridge.Failed("the kernel is gone") })
  let broken = body(mcp_server.answer("mcp-test", call))
  assert failed(broken) == Ok(True)
  assert text(broken) == Ok(["the kernel is gone"])

  bridge.retire("mcp-test")
  assert failed(body(mcp_server.answer("mcp-test", call))) == Ok(True)

  let other = string.replace(call, "\"name\":\"python\"", "\"name\":\"shell\"")
  assert json.parse(
      body(mcp_server.answer("mcp-test", other)),
      decode.at(["error", "code"], decode.int),
    )
    == Ok(-32_602)
}
