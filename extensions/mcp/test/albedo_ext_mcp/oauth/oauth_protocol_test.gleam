//// Which protected resource a server URL belongs to: its query aside, the
//// URL is the resource or lies under its path, and a look-alike host or
//// sibling path is another resource.

import albedo_ext_mcp/oauth/oauth_protocol
import albedo_property
import gleam/dict
import gleam/dynamic
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck

fn within(server: String, resource: String) -> Bool {
  let assert Ok(server) = oauth_protocol.canonical(server)
  let assert Ok(resource) = oauth_protocol.canonical(resource)
  oauth_protocol.within(server, resource)
}

fn query_generator() -> qcheck.Generator(String) {
  qcheck.from_generators(qcheck.return("writes=none"), [
    qcheck.return("a=1&b=2"),
    qcheck.return("next=/mcp/"),
    qcheck.return("u=https://other.example/mcp"),
    qcheck.return(""),
  ])
}

pub fn a_server_urls_query_does_not_change_its_resource_test() -> Nil {
  let resource = "https://mcp.example/mcp"
  use query <- albedo_property.run(20, query_generator())
  assert within(resource <> "?" <> query, resource)
  assert within(resource <> "/?" <> query, resource)
  assert within(resource <> "/v2?" <> query, resource)
  assert within("HTTPS://MCP.Example/mcp?" <> query, resource)
  assert !within("https://mcp.example/mcpx?" <> query, resource)
  assert !within("https://mcp.example/?" <> query, resource)
  assert !within("https://mcp.example.evil.example/mcp?" <> query, resource)
  assert !within("https://other.example/?" <> query <> "/mcp", resource)
}

pub fn a_resource_with_a_query_covers_only_that_query_test() -> Nil {
  let resource = "https://mcp.example/mcp?tenant=a"
  assert within(resource, resource)
  assert !within("https://mcp.example/mcp?tenant=b", resource)
  assert !within("https://mcp.example/mcp", resource)
  assert !within("https://mcp.example/mcp/v2?tenant=a", resource)
}

pub fn resource_metadata_is_asked_for_with_the_query_first_test() -> Nil {
  let root = "https://mcp.example/.well-known/oauth-protected-resource"
  assert oauth_protocol.resource_metadata_locations(
      "https://mcp.example/mcp?tenant=a",
    )
    == Ok([root <> "/mcp?tenant=a", root <> "/mcp", root])
  assert oauth_protocol.resource_metadata_locations("https://mcp.example/mcp/")
    == Ok([root <> "/mcp", root])
  assert oauth_protocol.resource_metadata_locations("https://mcp.example?a=1")
    == Ok([root <> "?a=1", root])
  assert oauth_protocol.resource_metadata_locations("https://mcp.example")
    == Ok([root])
  assert oauth_protocol.resource_metadata_locations("mcp.example/mcp")
    == Error(Nil)
}

fn scopes() -> qcheck.Generator(List(String)) {
  let word =
    qcheck.from_generators(qcheck.return("read"), [
      qcheck.return("write"),
      qcheck.return("admin"),
      qcheck.return("files:read"),
    ])
  qcheck.generic_list(word, length_from: qcheck.bounded_int(0, 3))
  |> qcheck.map(list.unique)
}

/// A 401 challenge's scopes are authoritative, so the next sign-in asks for
/// them together with the scopes granted before (2026-07-28
/// basic/authorization, "Scope Selection Strategy"). A pending step-up
/// already holds that union and is asked for as it stands.
pub fn a_challenges_scopes_are_asked_for_with_the_granted_ones_test() -> Nil {
  use #(granted, challenge) <- albedo_property.run(
    50,
    qcheck.tuple2(scopes(), scopes()),
  )
  let saved =
    [#("scope", granted), #("challengeScope", challenge)]
    |> list.filter(fn(entry) { entry.1 != [] })
    |> list.map(fn(entry) {
      #(entry.0, dynamic.string(string.join(entry.1, " ")))
    })
    |> dict.from_list
  let asked = case oauth_protocol.requested(saved) {
    Some(scope) -> string.split(scope, " ")
    None -> []
  }
  assert list.sort(asked, string.compare)
    == list.sort(list.unique(list.append(granted, challenge)), string.compare)
  let pending = dict.insert(saved, "stepUp", dynamic.string("files:write"))
  assert oauth_protocol.requested(pending) == Some("files:write")
}

/// A server's error text reaches terminals and sign-in records as one inert
/// line: its escape sequences, control characters and direction marks go,
/// whichever request it refused.
pub fn a_refusal_is_one_inert_line_test() -> Nil {
  let field = fn(name, value) { #(dynamic.string(name), dynamic.string(value)) }
  let refused =
    oauth_protocol.described(
      "client registration",
      400,
      Some(
        dynamic.properties([
          field("error", "invalid_client_metadata\u{1b}[2J"),
          field(
            "error_description",
            "\u{1b}]52;c;cHduZWQ=\u{7}\u{1b}[31mfake\nline\u{202e}",
          ),
        ]),
      ),
    )
  assert string.starts_with(
    refused,
    "client registration was refused (invalid_client_metadata",
  )
  assert !list.any(
    ["\u{1b}", "\u{7}", "\n", "\u{202e}", "]52;"],
    string.contains(refused, _),
  )
}

/// A server's error text is cut before it reaches a log or a sign-in record:
/// the `error` code as well as its description.
pub fn a_refusal_keeps_only_a_bounded_part_of_the_servers_words_test() -> Nil {
  let answer = fn(fields: List(#(String, String))) {
    Some(
      dynamic.properties(
        list.map(fields, fn(field) {
          #(dynamic.string(field.0), dynamic.string(field.1))
        }),
      ),
    )
  }
  let long = string.repeat("e", 50_000)
  let code =
    oauth_protocol.described(
      "the token request",
      400,
      answer([#("error", long)]),
    )
  let both =
    oauth_protocol.described(
      "the token request",
      400,
      answer([#("error", long), #("error_description", long)]),
    )
  // 64 scalars of the code, 512 of the description, and albedo's words.
  assert string.length(code) <= 64 + 40
  assert string.length(both) <= 64 + 512 + 40
  assert oauth_protocol.described(
      "the token request",
      400,
      answer([#("error", "invalid_grant")]),
    )
    == "the token request was refused (invalid_grant)"
}
