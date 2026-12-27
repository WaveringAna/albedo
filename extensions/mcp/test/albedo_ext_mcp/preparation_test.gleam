//// What a session is told of a configured server that did not connect: the
//// reason it did not, such as the protocol versions a server lists when it
//// speaks none albedo speaks, travels with the server into its warning
//// (2026-07-28 basic/versioning: surface an error when no compatible version
//// exists). An editor's server that does not open is offline in the same
//// way and leaves the others joined, as ACP's session setup asks: "If a
//// server fails to launch or connect, the Agent SHOULD continue without that
//// server and tell the user".

import albedo_ext_mcp/catalog/catalogue
import albedo_ext_mcp/servers/endpoint
import albedo_ext_mcp/servers/preparation
import albedo_sdk/mcp_check
import gleam/dynamic
import gleam/erlang/process
import gleam/list
import gleam/option.{None}
import gleam/result

pub fn an_unavailable_server_is_warned_about_with_why_test() -> Nil {
  let versions =
    "the MCP server refused every protocol albedo speaks with it; it lists 2027-01-01"
  let exited = "the MCP server exited with status 1"
  let described =
    preparation.describe(
      [],
      [
        #(
          "refuser",
          dynamic.nil(),
          preparation.Unavailable(mcp_check.Failure(
            mcp_check.Incompatible,
            versions,
          )),
        ),
        #(
          "down",
          dynamic.nil(),
          preparation.Unavailable(mcp_check.Failure(
            mcp_check.Unreachable,
            exited,
          )),
        ),
        #("locked", dynamic.nil(), preparation.NeedsSignIn("sign in")),
      ],
      "mcp",
      fn(name, _) { name },
    )
  assert list.map(described.unavailable, preparation.unavailable_warning)
    == [
      "MCP server 'refuser' is unavailable ("
        <> versions
        <> "); its tools join the session once it connects",
      "MCP server 'down' is unavailable ("
        <> exited
        <> "); its tools join the session once it connects",
    ]
}

/// Joins each editor candidate as `outcomes` scripts it by name.
fn editor_overlay(
  names: List(String),
  outcomes: fn(String) -> Result(Nil, preparation.Failure),
) -> Result(#(List(String), List(preparation.Offline)), String) {
  let empty = #([], catalogue.Summary("", [], [], [], []))
  let candidates =
    list.map(names, fn(name) { #(name, dynamic.nil(), dynamic.nil()) })
  preparation.overlay(
    candidates,
    #(fn(_, _) { None }, fn(_, _, _) { Nil }),
    endpoint.Owner(process.self()),
    fn(name, config, secrets, cache, _) {
      case outcomes(name) {
        Ok(Nil) ->
          Ok(#(
            name,
            config,
            secrets,
            empty,
            preparation.Check(empty, "fingerprint", cache.1),
          ))
        Error(failure) -> Error(failure)
      }
    },
  )
  |> result.map(fn(prepared) {
    #(list.map(prepared.0, fn(joined) { joined.0 }), prepared.1)
  })
}

pub fn an_editor_server_that_does_not_open_leaves_the_others_joined_test() -> Nil {
  let down =
    preparation.Unavailable(mcp_check.Failure(
      mcp_check.Unreachable,
      "the MCP server exited with status 1",
    ))
  let old =
    preparation.Unavailable(mcp_check.Failure(
      mcp_check.Incompatible,
      "it lists 2027-01-01",
    ))
  let outcomes = fn(name) {
    case name {
      "down" -> Error(down)
      "locked" -> Error(preparation.NeedsSignIn("sign in"))
      "old" -> Error(old)
      _ -> Ok(Nil)
    }
  }
  assert editor_overlay(["first", "down", "locked", "old", "last"], outcomes)
    == Ok(
      #(["first", "last"], [
        #("down", dynamic.nil(), down),
        #("locked", dynamic.nil(), preparation.NeedsSignIn("sign in")),
        #("old", dynamic.nil(), old),
      ]),
    )
  assert editor_overlay(["first", "broken"], fn(name) {
      case name {
        "broken" -> Error(preparation.Invalid("MCP configuration is invalid"))
        _ -> Ok(Nil)
      }
    })
    == Error("editor MCP servers are invalid")
}
