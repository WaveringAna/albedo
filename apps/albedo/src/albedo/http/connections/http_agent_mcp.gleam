//// The loopback listener an external agent's MCP client reaches. It serves
//// one route, `POST /mcp/<token>`, where the token names a conversation
//// (`acp_client/bridge`). It takes no daemon credential and reaches no other
//// route, so an agent holding its address can run python for its own
//// conversation and nothing else.

import albedo/agent/acp_client/bridge
import albedo/agent/acp_client/mcp_server
import gleam/bit_array
import gleam/bytes_tree
import gleam/http.{Post}
import gleam/http/request
import gleam/http/response
import gleam/result
import mist

/// A python cell's source fits well under this.
const body_limit = 8_388_608

pub fn route(
  req: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  case
    req.method,
    request.path_segments(req),
    request.get_header(req, "origin")
  {
    // An agent's client is a program, not a page: a browser names its origin.
    _, _, Ok(_) -> plain(403, "this address does not serve browsers")
    Post, ["mcp", token], Error(Nil) -> {
      let text =
        mist.read_body(req, body_limit)
        |> result.replace_error(Nil)
        |> result.try(fn(read) { bit_array.to_string(read.body) })
      case text {
        Error(Nil) -> plain(400, "the body could not be read as UTF-8 text")
        Ok(text) ->
          case answer(token, text) {
            Error(Nil) -> plain(410, "the agent's relay disconnected")
            Ok(mcp_server.Accepted) -> plain(202, "")
            Ok(mcp_server.Body(body)) ->
              response.new(200)
              |> response.set_header("content-type", "application/json")
              |> response.set_header("cache-control", "no-store")
              |> response.set_body(mist.Bytes(bytes_tree.from_string(body)))
          }
      }
    }
    _, ["mcp", _], Error(Nil) ->
      plain(405, "this address takes POST")
      |> response.set_header("allow", "POST")
    _, _, Error(Nil) -> plain(404, "not an MCP address")
  }
}

fn answer(token: String, text: String) -> Result(mcp_server.Reply, Nil) {
  case token {
    "relay-" <> _ -> {
      use reply <- result.map(bridge.callback(token, text))
      case reply {
        "" -> mcp_server.Accepted
        _ -> mcp_server.Body(reply)
      }
    }
    _ -> Ok(mcp_server.answer(token, text))
  }
}

fn plain(status: Int, text: String) -> response.Response(mist.ResponseData) {
  response.new(status)
  |> response.set_header("content-type", "text/plain; charset=utf-8")
  |> response.set_header("cache-control", "no-store")
  |> response.set_body(mist.Bytes(bytes_tree.from_string(text)))
}
