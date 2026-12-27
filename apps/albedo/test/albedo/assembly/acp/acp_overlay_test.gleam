//// Editor MCP overlays (`acp.resolve_servers`, `acp.same_overlay`), against
//// robot-docs/acp.md "MCP overlays": server names are unique, a server the
//// daemon already configures is dropped before validation, a stdio command
//// is an absolute path with unique environment names, and an HTTP server's
//// header names are unique ignoring case. Two overlays are the same when
//// they hold the same servers by name, whatever the order of servers,
//// environment variables or headers, and whatever the case of header names.
////
//// The defects are a duplicate or invalid server accepted, a configured
//// server validated or kept, a resupplied overlay treated as changed because
//// the editor reordered it (which would restart a running turn's tools), and
//// a changed value treated as the same. The end-to-end cases sent one
//// overlay of each kind through a daemon.
////
//// A server's endpoint fingerprint, which an editor server's subscriptions
//// keep across attaches, holds when only header or variable values change,
//// so a rotated token pauses nothing, and changes with the url, the command,
//// its arguments, or a header or variable name.

import albedo/assembly/acp/acp
import albedo/assembly/acp/acp_session
import albedo/support/scratch
import albedo_property
import albedo_sdk/editor_mcp.{EnvVariable, Header, HttpServer, McpServer}
import gleam/int
import gleam/list
import gleam/string
import qcheck.{type Generator}

fn name() -> Generator(String) {
  qcheck.from_generators(qcheck.constant("a"), [
    qcheck.constant("b"),
    qcheck.constant("c"),
  ])
}

fn server() -> Generator(editor_mcp.McpServer) {
  let pairs = fn(names: #(String, String, String)) {
    qcheck.generic_list(
      qcheck.tuple2(
        qcheck.from_generators(qcheck.constant(names.0), [
          qcheck.constant(names.1),
          qcheck.constant(names.2),
        ]),
        qcheck.from_generators(qcheck.constant("1"), [qcheck.constant("2")]),
      ),
      qcheck.bounded_int(0, 3),
    )
  }
  qcheck.from_generators(
    qcheck.map4(
      name(),
      qcheck.from_generators(qcheck.constant("/bin/tool"), [
        qcheck.constant("tool"),
        qcheck.constant("./tool"),
      ]),
      qcheck.generic_list(
        qcheck.from_generators(qcheck.constant("-v"), [qcheck.constant("x")]),
        qcheck.bounded_int(0, 2),
      ),
      pairs(#("HOME", "PATH", "home")),
      fn(name, command, args, env) {
        McpServer(
          name,
          command,
          args,
          list.map(env, fn(pair) { EnvVariable(pair.0, pair.1) }),
        )
      },
    ),
    [
      qcheck.map3(
        name(),
        qcheck.from_generators(qcheck.constant("https://a/mcp"), [
          qcheck.constant("http://b/mcp"),
        ]),
        pairs(#("Authorization", "authorization", "X-Key")),
        fn(name, url, headers) {
          HttpServer(
            name,
            url,
            list.map(headers, fn(pair) { Header(pair.0, pair.1) }),
          )
        },
      ),
    ],
  )
}

fn unique(names: List(String)) -> Bool {
  list.length(list.unique(names)) == list.length(names)
}

/// What the documented rules say about one server.
fn valid(server: editor_mcp.McpServer) -> Bool {
  case server {
    McpServer(_, command, _, env) ->
      string.starts_with(command, "/")
      && unique(list.map(env, fn(variable) { variable.name }))
    HttpServer(_, _, headers) ->
      unique(list.map(headers, fn(header) { string.lowercase(header.name) }))
  }
}

pub fn overlays_resolve_by_the_documented_rules_test() -> Nil {
  use #(servers, configured) <- albedo_property.run(
    400,
    qcheck.tuple2(
      qcheck.generic_list(server(), qcheck.bounded_int(0, 3)),
      qcheck.generic_list(name(), qcheck.bounded_int(0, 2)),
    ),
  )
  let resolved = acp.resolve_servers(servers, configured)
  let kept =
    list.filter(servers, fn(server) { !list.contains(configured, server.name) })
  case unique(list.map(servers, fn(server) { server.name })) {
    False -> {
      let assert Error(acp.Conflict(_)) = resolved
      Nil
    }
    True ->
      case list.all(kept, valid) {
        True -> {
          assert resolved == Ok(kept)
        }
        False -> {
          let assert Error(acp.Invalid(_)) = resolved
          Nil
        }
      }
  }
}

/// A rearrangement an editor may make when it resupplies an overlay.
fn rearranged(
  servers: List(editor_mcp.McpServer),
  seed: Int,
) -> List(editor_mcp.McpServer) {
  servers
  |> list.map(fn(server) {
    case server {
      McpServer(name, command, args, env) ->
        McpServer(name, command, args, rotate(env, seed))
      HttpServer(name, url, headers) ->
        HttpServer(
          name,
          url,
          rotate(headers, seed)
            |> list.map(fn(header) {
              case int.is_odd(seed) {
                True -> Header(string.uppercase(header.name), header.value)
                False -> header
              }
            }),
        )
    }
  })
  |> rotate(seed)
}

fn rotate(items: List(a), by: Int) -> List(a) {
  case items {
    [] -> []
    _ -> {
      let #(front, back) = list.split(items, by % list.length(items))
      list.append(back, list.reverse(front))
    }
  }
}

/// One value changed: what the server runs, connects to, or sends.
fn changed(server: editor_mcp.McpServer, which: Int) -> editor_mcp.McpServer {
  case server, which % 3 {
    McpServer(name, command, args, env), 0 ->
      McpServer(name, command <> "2", args, env)
    McpServer(name, command, args, env), 1 ->
      McpServer(name, command, ["changed", ..args], env)
    McpServer(name, command, args, env), _ ->
      McpServer(name, command, args, [EnvVariable("NEW", "1"), ..env])
    HttpServer(name, url, headers), 0 -> HttpServer(name, url <> "/2", headers)
    HttpServer(name, url, headers), _ ->
      HttpServer(name, url, [Header("X-New", "1"), ..headers])
  }
}

/// Valid overlays only: unique names, and unique env and header names.
fn overlay() -> Generator(List(editor_mcp.McpServer)) {
  qcheck.generic_list(server(), qcheck.bounded_int(0, 3))
  |> qcheck.map(fn(servers) {
    let servers = distinct_by(servers, fn(server) { server.name })
    list.map(servers, fn(server) {
      case server {
        McpServer(name, _, args, env) ->
          McpServer(
            name,
            "/bin/tool",
            args,
            distinct_by(env, fn(variable) { variable.name }),
          )
        HttpServer(name, url, headers) ->
          HttpServer(
            name,
            url,
            distinct_by(headers, fn(header) { string.lowercase(header.name) }),
          )
      }
    })
  })
}

pub fn the_same_overlay_ignores_order_and_header_case_only_test() -> Nil {
  use #(servers, seed, which) <- albedo_property.run(
    400,
    qcheck.tuple3(overlay(), qcheck.bounded_int(0, 7), qcheck.bounded_int(0, 5)),
  )
  assert acp.same_overlay(servers, rearranged(servers, seed))
  case servers {
    [] -> Nil
    [first, ..rest] -> {
      let index = which % list.length(servers)
      let edited =
        list.index_map(servers, fn(server, at) {
          case at == index {
            True -> changed(server, which)
            False -> server
          }
        })
      assert !acp.same_overlay(servers, edited)
      // A server added or dropped is a different overlay.
      assert !acp.same_overlay(servers, rest)
      let _ = first
      Nil
    }
  }
}

pub fn an_endpoint_fingerprint_ignores_values_only_test() -> Nil {
  let home = scratch.directory("albedo-acp-endpoints-")
  let endpoint = fn(server) {
    let assert Ok([acp.Identity(_, fingerprint)]) =
      acp.endpoints(home, [server])
    fingerprint
  }
  {
    use #(servers, seed, which) <- albedo_property.run(
      400,
      qcheck.tuple3(
        overlay(),
        qcheck.bounded_int(0, 7),
        qcheck.bounded_int(0, 5),
      ),
    )
    list.each(servers, fn(server) {
      let assert [moved] = rearranged([server], seed)
      assert endpoint(server) == endpoint(moved)
      assert endpoint(server) == endpoint(revalued(server))
      assert endpoint(server) != endpoint(changed(server, which))
    })
  }
  scratch.cleanup(home)
}

/// `server` with every header and variable value replaced.
fn revalued(server: editor_mcp.McpServer) -> editor_mcp.McpServer {
  case server {
    McpServer(name, command, args, env) ->
      McpServer(
        name,
        command,
        args,
        list.map(env, fn(variable) { EnvVariable(variable.name, "rotated") }),
      )
    HttpServer(name, url, headers) ->
      HttpServer(
        name,
        url,
        list.map(headers, fn(header) { Header(header.name, "Bearer rotated") }),
      )
  }
}

/// The first item of each key, in order.
fn distinct_by(items: List(a), key: fn(a) -> b) -> List(a) {
  list.fold(items, #([], []), fn(state, item) {
    let #(kept, seen) = state
    case list.contains(seen, key(item)) {
      True -> state
      False -> #([item, ..kept], [key(item), ..seen])
    }
  }).0
  |> list.reverse
}

/// What the session actor does with an attach's overlay, over the whole
/// domain of (overlay changed, actor's overlay not yet loaded, session busy):
/// robot-docs/acp.md "MCP overlays". A running turn keeps an overlay that is
/// resupplied identically and already loaded; any other attach needs the
/// idle boundary, where it publishes and reloads. A lost or unreloaded
/// overlay reloads even when the attach brings nothing new, so an empty
/// overlay is reloaded after the attachment owner restarts.
pub fn an_overlay_changes_only_at_the_idle_boundary_test() -> Nil {
  list.each([False, True], fn(changed) {
    list.each([False, True], fn(pending) {
      list.each([False, True], fn(busy) {
        let needs_work = changed || pending
        let expected = case needs_work, busy {
          False, _ -> acp_session.AlreadyCurrent
          True, True -> acp_session.Refuse
          True, False -> acp_session.Install
        }
        assert acp_session.publication(changed, pending, busy) == expected
      })
    })
  })
}
