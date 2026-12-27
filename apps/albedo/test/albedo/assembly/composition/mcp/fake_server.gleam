//// `e2e/fake_mcp_http_server.py` as the MCP suites run it: one process a case,
//// driven by a JSON command a line, and its log of every request it received.

import albedo/assembly/composition/mcp/payload
import albedo_ext_mcp/client
import albedo_ports
import albedo_property/poll
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/port.{type Port}
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// The revision a `--modern` fake speaks.
pub const modern = "2026-07-28"

/// A running fake: the port that takes its commands, and its MCP endpoint.
pub type Fake {
  Fake(port: Port, url: String)
}

/// Starts a fake with the server's own command-line `flags`.
pub fn start(flags: List(String)) -> Fake {
  let assert Ok(python) = albedo_ports.find_executable("python3")
  let port =
    albedo_ports.open(python, [
      albedo_ports.Args(["-u", "../../e2e/fake_mcp_http_server.py", ..flags]),
      albedo_ports.Line(16_777_216),
      albedo_ports.UseStdio,
      albedo_ports.Binary,
      albedo_ports.ExitStatus,
      albedo_ports.Hide,
    ])
  let assert Ok(url) = json.parse(read_line(port, <<>>), decode.string)
  Fake(port, url)
}

fn read_line(port: Port, held: BitArray) -> String {
  case albedo_ports.next(port, 20_000) {
    Ok(albedo_ports.LineData(bytes, True)) -> {
      let assert Ok(text) = bit_array.to_string(<<held:bits, bytes:bits>>)
      text
    }
    Ok(albedo_ports.LineData(bytes, False)) ->
      read_line(port, <<held:bits, bytes:bits>>)
    Ok(albedo_ports.Exited(status)) ->
      panic as { "the fake MCP server exited: " <> string.inspect(status) }
    _ -> panic as "the fake MCP server did not answer"
  }
}

/// One command to the fake, and its answer.
pub fn ask(fake: Fake, command: json.Json) -> Dynamic {
  albedo_ports.command(fake.port, <<json.to_string(command):utf8, "\n">>)
  let assert Ok(answer) = json.parse(read_line(fake.port, <<>>), decode.dynamic)
  answer
}

pub fn stop(fake: Fake) -> Nil {
  albedo_ports.close(fake.port)
}

/// One request the fake received.
pub type Seen {
  Seen(
    verb: String,
    session: Option(String),
    version: Option(String),
    token: Option(String),
    literal: Option(String),
    method_header: Option(String),
    name_header: Option(String),
    param_header: Option(String),
    /// Every `Mcp-Param-*` header the request carried, by lowercased name.
    params: Dict(String, String),
    last_event: Option(String),
    message: Option(Dynamic),
  )
}

/// Every request the fake received, oldest first.
pub fn seen(fake: Fake) -> List(Seen) {
  let text = fn(key) {
    decode.optional_field(key, None, decode.optional(decode.string), fn(value) {
      decode.success(value)
    })
  }
  let entry = {
    use verb <- decode.field("verb", decode.string)
    use session <- decode.then(text("session"))
    use version <- decode.then(text("version"))
    use token <- decode.then(text("token"))
    use literal <- decode.then(text("literal"))
    use method <- decode.then(text("method"))
    use name <- decode.then(text("name"))
    use param <- decode.then(text("param"))
    use params <- decode.optional_field(
      "params",
      dict.new(),
      decode.dict(decode.string, decode.string),
    )
    use last <- decode.then(text("last_event"))
    use message <- decode.field("message", decode.optional(decode.dynamic))
    decode.success(Seen(
      verb,
      session,
      version,
      token,
      literal,
      method,
      name,
      param,
      params,
      last,
      message,
    ))
  }
  let assert Ok(all) =
    decode.run(
      ask(fake, json.object([#("seen", json.null())])),
      decode.list(entry),
    )
  all
}

pub fn posts(fake: Fake) -> List(Seen) {
  list.filter(seen(fake), fn(entry) { entry.verb == "POST" })
}

/// The JSON-RPC method a request named, "" for one without a message.
pub fn method(entry: Seen) -> String {
  case entry.message {
    Some(message) ->
      decode.run(message, decode.at(["method"], decode.string))
      |> option.from_result
      |> option.unwrap("")
    None -> ""
  }
}

pub fn transport(fake: Fake) -> client.Transport {
  client.Http(
    fake.url,
    [#("x-fake-token", "stored-token"), #("x-fake-literal", "configured")],
    None,
  )
}

pub fn open(fake: Fake) -> client.Client {
  let assert Ok(opened) = client.start(transport(fake), 10_000, process.self())
  opened
}

/// Waits up to `remaining` milliseconds for `check`, or fails with `what`.
pub fn await(check: fn() -> Bool, what: String, remaining: Int) -> Nil {
  case poll.eventually(remaining, 20, check) {
    True -> Nil
    False -> panic as what
  }
}

pub fn assert_session_named(
  container: Dynamic,
  id: String,
  name: String,
) -> Nil {
  let meta = payload.field(container, "_meta", decode.dynamic)
  let named = payload.field(meta, "sh.albedo/session", decode.dynamic)
  assert payload.field(named, "id", decode.string) == id
  assert payload.field(named, "name", decode.string) == name
}

/// Checks that every message sent names the session, and answers the methods.
pub fn assert_all_posts_name_session(
  fake: Fake,
  id: String,
  name: String,
) -> List(String) {
  let sent = posts(fake)
  assert sent != []
  list.each(sent, fn(entry) {
    let assert Some(message) = entry.message
    case decode.run(message, decode.at(["params"], decode.dynamic)) {
      Ok(params) -> assert_session_named(params, id, name)
      Error(_) ->
        case decode.run(message, decode.at(["result"], decode.dynamic)) {
          Ok(result) -> assert_session_named(result, id, name)
          Error(_) -> Nil
        }
    }
  })
  list.map(sent, method)
}

/// A 2026-07-28 fake with two resources a client may watch, and no tools.
pub fn start_with_resources() -> Fake {
  start([
    "--modern",
    "--tools",
    "[]",
    "--resources",
    "{\"file:///a\": \"A\", \"file:///b\": \"B\"}",
    "--resource-subscribe",
  ])
}

/// The requests that named the method `method_name`.
pub fn requests(fake: Fake, method_name: String) -> List(Seen) {
  posts(fake) |> list.filter(fn(entry) { method(entry) == method_name })
}

/// The `params` of a request's message.
pub fn params(entry: Seen) -> Dynamic {
  let assert Some(message) = entry.message
  payload.field(message, "params", decode.dynamic)
}
