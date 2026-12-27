//// The client that the MCP conformance suite
//// (github.com/modelcontextprotocol/conformance) tests. For each client
//// scenario the suite starts a server and runs this module with its URL, the
//// scenario in MCP_CONFORMANCE_SCENARIO and its data in
//// MCP_CONFORMANCE_CONTEXT. It configures that server in a private
//// ALBEDO_HOME and opens it as a session's preparation does (the configured
//// transport, `client.start_for` naming the session, then discovery), makes
//// the calls a model would
//// through `dispatch`, and signs in through the daemon's sign-in service
//// whenever albedo says the server needs it, standing in for the person.
//// `test/manual/live/mcp_conformance.py` builds it and runs the suite.

import albedo_bytes/ids
import albedo_clock
import albedo_env
import albedo_ext_mcp/catalog/catalogue
import albedo_ext_mcp/catalog/dispatch
import albedo_ext_mcp/client
import albedo_ext_mcp/client/client_progress
import albedo_ext_mcp/configuration/secrets
import albedo_ext_mcp/oauth/sign_in
import albedo_ext_mcp/servers/endpoint
import albedo_ext_mcp/servers/servers
import albedo_file
import albedo_http/buffered
import albedo_property/poll
import albedo_sdk/network_context
import albedo_sdk/oauth_flows
import albedo_sdk/settings
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const server = "conformance"

/// The person signs in when albedo asks and tries the step again, at most
/// this many times for one step.
const sign_ins_per_step = 2

/// How long a sign-in may take once the browser reached the callback.
const sign_in_ms = 20_000

/// Why a step stopped.
type Stop {
  /// Albedo says the server needs the user to sign in, and why.
  SignInNeeded(reason: String)
  Stopped(reason: String)
}

pub fn main() -> Nil {
  let status = case run() {
    Ok(Nil) -> 0
    Error(reason) -> {
      say("stopped: " <> reason)
      1
    }
  }
  halt(status)
}

fn run() -> Result(Nil, String) {
  use url <- result.try(case plain_arguments() {
    [url, ..] -> Ok(charlist.to_string(url))
    [] -> Error("usage: conformance_client <server url>")
  })
  use home <- result.try(case albedo_env.lookup("ALBEDO_HOME") {
    Some(home) if home != "" -> Ok(home)
    _ -> Error("ALBEDO_HOME must name a private directory")
  })
  use service <- result.try(
    oauth_flows.start() |> result.replace_error("no sign-in service"),
  )
  use context <- result.try(context())
  let scenario =
    albedo_env.lookup("MCP_CONFORMANCE_SCENARIO") |> option.unwrap("")
  use config <- result.try(configure(home, url, context, scenario))
  use secrets <- result.try(secrets.server_at(home, server))
  let session = Some(client.identity(uuid_v7(), server))
  use #(opened, catalogue) <- result.try(
    as_person(home, service, sign_ins_per_step, fn() {
      connect(config, secrets, session)
    }),
  )
  let #(operations, summary) = catalogue
  say(
    "opened "
    <> era(opened.client)
    <> " with "
    <> int.to_string(list.length(operations))
    <> " operations",
  )
  operations
  |> list.flat_map(fn(operation) {
    case operation.kind {
      catalogue.Tool -> [
        #(operation, arguments(scenario, context, operations, operation)),
      ]
      catalogue.Resource ->
        list.map(summary.resources, fn(item) {
          #(operation, object([#("uri", dynamic.string(item.identifier))]))
        })
      catalogue.Prompt ->
        list.map(summary.prompts, fn(item) {
          #(operation, object([#("name", dynamic.string(item.identifier))]))
        })
    }
  })
  |> list.each(fn(invocation) {
    call(home, service, opened, invocation.0, invocation.1)
  })
  endpoint.close(opened)
  say("closed")
  Ok(Nil)
}

/// The suite's scenario data, an empty object when it sends none.
fn context() -> Result(Dynamic, String) {
  case albedo_env.lookup("MCP_CONFORMANCE_CONTEXT") {
    None -> Ok(object([]))
    Some(text) ->
      json.parse(text, decode.dynamic)
      |> result.replace_error("MCP_CONFORMANCE_CONTEXT is not JSON")
  }
}

/// Saves the server as a user configures one, with the client the
/// scenario pre-registered, and reads its definition back as the daemon does.
/// A 2025-03-26 scenario's server publishes no resource metadata, so its
/// version is pinned, as the user of such a server pins it.
fn configure(
  home: String,
  url: String,
  context: Dynamic,
  scenario: String,
) -> Result(Dynamic, String) {
  let pin = case string.starts_with(scenario, "auth/2025-03-26-") {
    True -> [#("protocolVersion", json.string("2025-03-26"))]
    False -> []
  }
  let definition =
    json.object([
      #("type", json.string("http")),
      #("url", json.string(url)),
      ..pin
    ])
  use _ <- result.try(write(
    home,
    "extensions.json",
    json.object([
      #(
        "mcp",
        json.object([#("servers", json.object([#(server, definition)]))]),
      ),
    ]),
  ))
  use _ <- result.try(case registered_client(context) {
    None -> Ok(Nil)
    Some(client) ->
      write(
        home,
        "creds.json",
        json.object([
          #(
            "mcp",
            json.object([#(server, json.object([#("oauthClient", client)]))]),
          ),
        ]),
      )
  })
  settings.read_extension_section(home, "mcp")
  |> result.try(fn(mcp) {
    dict.get(mcp, "servers")
    |> result.try(fn(servers) {
      decode.run(servers, decode.at([server], decode.dynamic))
      |> result.replace_error(Nil)
    })
    |> result.replace_error("extensions.json has no " <> server <> " server")
  })
}

/// The OAuth client a scenario registered ahead of time, as the user would
/// configure it.
fn registered_client(context: Dynamic) -> option.Option(json.Json) {
  let decoder = {
    use id <- decode.field("client_id", decode.string)
    use secret <- decode.optional_field(
      "client_secret",
      json.null(),
      decode.map(decode.string, json.string),
    )
    decode.success(
      json.object([#("clientId", json.string(id)), #("clientSecret", secret)]),
    )
  }
  decode.run(context, decoder) |> option.from_result
}

fn write(
  home: String,
  name: String,
  document: json.Json,
) -> Result(Nil, String) {
  albedo_file.write_private(
    albedo_file.join(home, name),
    bit_array.from_string(json.to_string(document)),
  )
  |> result.replace_error("could not write " <> name)
}

/// `endpoint.connect` keeping the reason a server did not open.
fn connect(
  config: Dynamic,
  secrets: Dynamic,
  session: Option(client.Identity),
) -> Result(#(endpoint.Endpoint, endpoint.Catalogue), Stop) {
  use #(startup, call) <- result.try(
    servers.timeouts(config)
    |> result.replace_error(Stopped("invalid timeouts")),
  )
  use transport <- result.try(
    servers.transport(server, config, secrets)
    |> result.replace_error(Stopped("invalid transport")),
  )
  case client.start_for(transport, startup, process.self(), session, []) {
    Error(client.NeedsSignIn(reason)) -> Error(SignInNeeded(reason))
    Error(client.Failed(reason, _)) -> Error(Stopped(reason))
    Ok(connection) -> {
      let opened = endpoint.Endpoint(server, connection, call, config)
      case endpoint.discover(opened) {
        Ok(catalogue) -> Ok(#(opened, catalogue))
        Error(endpoint.SignIn(reason)) -> {
          endpoint.close(opened)
          Error(SignInNeeded(reason))
        }
        Error(endpoint.Unavailable(failure)) -> {
          endpoint.close(opened)
          Error(Stopped(failure.reason))
        }
      }
    }
  }
}

fn era(connection: client.Client) -> String {
  case client.modern(connection) {
    True -> "a 2026-07-28 server"
    False -> "a server through initialize"
  }
}

/// One operation as a model calls it. Its outcome is the model's to read, so
/// a refusal is reported rather than ending the run.
fn call(
  home: String,
  service: oauth_flows.Service,
  opened: endpoint.Endpoint,
  operation: catalogue.Operation,
  arguments: Dynamic,
) -> Nil {
  // As `bundle.call` asks: progress under a token, kept alive up to the
  // server's ceiling.
  let ceiling = int.max(operation.timeout, servers.call_ceiling(opened.config))
  let reporting =
    client_progress.Reporting(ceiling:, key: "", report: fn(_) { Nil })
  let outcome =
    as_person(home, service, sign_ins_per_step, fn() {
      dispatch.dispatch(operation, opened.client, arguments, reporting)
      |> result.map_error(fn(failure) {
        case failure {
          client.Unauthorized(reason) -> SignInNeeded(reason)
          failure -> Stopped(describe(failure))
        }
      })
    })
  let named =
    decode.one_of(decode.at(["uri"], decode.string), [
      decode.at(["name"], decode.string),
    ])
  let label =
    kind_name(operation.kind)
    <> " "
    <> result.unwrap(decode.run(arguments, named), operation.raw)
  say(case outcome {
    Ok(_) -> label <> ": ok"
    Error(reason) -> label <> ": " <> reason
  })
}

fn kind_name(kind: catalogue.Kind) -> String {
  case kind {
    catalogue.Tool -> "tool"
    catalogue.Resource -> "resource"
    catalogue.Prompt -> "prompt"
  }
}

fn describe(failure: client.Failure) -> String {
  case failure {
    client.Timeout -> "timed out"
    client.Rejected(code, message) ->
      "refused (" <> int.to_string(code) <> "): " <> message
    client.Lost(reason) -> "lost: " <> reason
    client.Invalid(reason) -> "invalid: " <> reason
    client.Unauthorized(reason) -> reason
  }
}

/// What a model passes a tool: the arguments the scenario names for it,
/// else the schema the scenario asks to have echoed, else a value of its
/// type for each required property.
fn arguments(
  scenario: String,
  context: Dynamic,
  operations: List(catalogue.Operation),
  operation: catalogue.Operation,
) -> Dynamic {
  case
    named_arguments(context, operation.raw),
    echoed_schema(scenario, operations, operation.raw)
  {
    Ok(arguments), _ -> arguments
    _, Ok(schema) -> object([#("schema", schema)])
    _, _ -> placeholders(operation.schema)
  }
}

/// The arguments the scenario's `toolCalls` give the tool `name`.
fn named_arguments(context: Dynamic, name: String) -> Result(Dynamic, Nil) {
  decode.run(context, decode.at(["toolCalls"], decode.list(decode.dynamic)))
  |> result.unwrap([])
  |> list.find_map(fn(call) {
    case decode.run(call, decode.at(["name"], decode.string)) {
      Ok(called) if called == name ->
        decode.run(call, decode.at(["arguments"], decode.dynamic))
        |> result.replace_error(Nil)
      _ -> Error(Nil)
    }
  })
}

/// For the 2020-12 preservation scenario's echo tool, the schema albedo holds
/// for the focal tool, which the scenario compares with the one it served.
fn echoed_schema(
  scenario: String,
  operations: List(catalogue.Operation),
  tool: String,
) -> Result(Dynamic, Nil) {
  case scenario, tool {
    "json-schema-2020-12-preservation", "json_schema_echo" ->
      list.find(operations, fn(other) {
        other.raw == "json_schema_2020_12_tool"
      })
      |> result.map(fn(focal) { focal.schema })
    _, _ -> Error(Nil)
  }
}

fn placeholders(schema: Dynamic) -> Dynamic {
  decode.run(schema, decode.at(["required"], decode.list(decode.string)))
  |> result.unwrap([])
  |> list.map(fn(name) {
    let kind =
      decode.run(schema, decode.at(["properties", name, "type"], decode.string))
      |> result.unwrap("string")
    #(name, placeholder(kind))
  })
  |> object
}

fn placeholder(kind: String) -> Dynamic {
  case kind {
    "integer" | "number" -> dynamic.int(1)
    "boolean" -> dynamic.bool(True)
    "object" -> object([])
    "array" -> dynamic.list([])
    _ -> dynamic.string("conformance")
  }
}

/// Runs `step`, signing in whenever albedo says the server needs it and
/// trying again, `left` times at most.
fn as_person(
  home: String,
  service: oauth_flows.Service,
  left: Int,
  step: fn() -> Result(a, Stop),
) -> Result(a, String) {
  case step() {
    Ok(value) -> Ok(value)
    Error(Stopped(reason)) -> Error(reason)
    Error(SignInNeeded(reason)) if left <= 0 ->
      Error("gave up signing in: " <> reason)
    Error(SignInNeeded(reason)) -> {
      say("asks for a sign-in: " <> reason)
      use _ <- result.try(sign_in(home, service))
      say("signed in")
      as_person(home, service, left - 1, step)
    }
  }
}

/// The sign-in the daemon starts when the user asks for one, on the run's
/// one sign-in service, with this process as the browser.
fn sign_in(home: String, service: oauth_flows.Service) -> Result(Nil, String) {
  let provider = "mcp:" <> server
  use resolved <- result.try(
    sign_in.resolve(home, provider)
    |> option.unwrap(Error("no sign-in for " <> provider)),
  )
  let id = uuid_v7()
  let intent =
    json.object([
      #("provider", json.string(provider)),
      #("flow", json.string("browser")),
      #("values", json.object([])),
    ])
    |> json.to_string
  use #(_, started) <- result.try(
    oauth_flows.start_identified(
      service,
      home,
      id,
      provider,
      resolved.shown,
      Some(resolved.login),
      Some(fn(creds, credential) { sign_in.keep(creds, provider, credential) }),
      intent,
      oauth_flows.Browser,
      fn() { None },
    )
    |> result.map_error(fn(failure) { failure.2 }),
  )
  use url <- result.try(
    json.parse(started, decode.at(["url"], decode.string))
    |> result.replace_error("the sign-in has no authorization URL"),
  )
  use _ <- result.try(browse(url))
  settled(service, home, id, sign_in_ms)
}

/// Opens the authorization URL and follows its redirect to albedo's
/// callback, as the browser does once the person approves.
fn browse(url: String) -> Result(Nil, String) {
  use answer <- result.try(get(url))
  let location =
    list.find_map(answer.headers, fn(header) {
      case string.lowercase(header.0) {
        "location" -> Ok(header.1)
        _ -> Error(Nil)
      }
    })
  case answer.status / 100, location {
    3, Ok(callback) -> get(callback) |> result.replace(Nil)
    _, _ ->
      Error(
        "the authorization endpoint answered HTTP "
        <> int.to_string(answer.status)
        <> " without a redirect",
      )
  }
}

fn get(url: String) -> Result(buffered.Response, String) {
  buffered.send(
    network_context.connection_options(),
    "GET",
    url,
    [],
    None,
    buffered.Timeouts(15_000, 5000),
    follow_redirects: False,
  )
  |> result.map_error(buffered.describe)
}

fn settled(
  service: oauth_flows.Service,
  home: String,
  id: String,
  left: Int,
) -> Result(Nil, String) {
  let outcome =
    poll.until(left, 50, fn() {
      case
        oauth_flows.get_identified(service, home, id, [])
        |> result.map_error(fn(failure) { failure.2 })
      {
        Error(reason) -> Ok(Error(reason))
        Ok(flow) -> {
          let state =
            json.parse(flow, decode.at(["state"], decode.string))
            |> result.unwrap("")
          case state {
            "complete" -> Ok(Ok(Nil))
            "waiting" | "exchanging" -> Error(Nil)
            _ -> {
              let detail =
                json.parse(
                  flow,
                  decode.at(["failure", "detail"], decode.string),
                )
                |> result.unwrap("")
              Ok(Error("the sign-in ended " <> state <> ": " <> detail))
            }
          }
        }
      }
    })
  case outcome {
    Ok(result) -> result
    Error(Nil) -> Error("the sign-in ended waiting: ")
  }
}

/// A fresh lowercase UUIDv7, as albedo names a session and clients name a
/// sign-in.
fn uuid_v7() -> String {
  let stamp =
    albedo_clock.system_ms()
    |> int.to_base16
    |> string.lowercase
    |> string.pad_start(12, "0")
  let random = ids.random_hex(9)
  string.slice(stamp, 0, 8)
  <> "-"
  <> string.slice(stamp, 8, 4)
  <> "-7"
  <> string.slice(random, 0, 3)
  <> "-8"
  <> string.slice(random, 3, 3)
  <> "-"
  <> string.slice(random, 6, 12)
}

fn object(fields: List(#(String, Dynamic))) -> Dynamic {
  fields
  |> list.map(fn(field) { #(dynamic.string(field.0), field.1) })
  |> dynamic.properties
}

fn say(line: String) -> Nil {
  io.println("albedo: " <> line)
}

@external(erlang, "init", "get_plain_arguments")
fn plain_arguments() -> List(Charlist)

@external(erlang, "erlang", "halt")
fn halt(status: Int) -> Nil
