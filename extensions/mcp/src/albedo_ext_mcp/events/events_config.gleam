//// The servers durable MCP subscriptions open: a configured one, read from
//// the saved settings, or one a session's ACP editor supplies now, read from
//// its overlay. Nothing here writes an editor's definition or secrets; a
//// subscription keeps only its endpoint fingerprint.

import albedo_ext_mcp/client
import albedo_ext_mcp/configuration/secrets
import albedo_ext_mcp/events/events_ledger
import albedo_ext_mcp/events/events_wire
import albedo_ext_mcp/servers/endpoint
import albedo_ext_mcp/servers/origin.{type Origin}
import albedo_ext_mcp/servers/servers
import albedo_protect
import albedo_sdk/editor_mcp
import albedo_sdk/settings
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// A server as a listener opens it. `fingerprint` is what a durable
/// subscription keeps to notice that the server changed; `connection` names
/// the definition with its secrets, so a held connection is replaced when
/// either changes. They differ only for an editor's server, whose fingerprint
/// leaves out header and variable values.
pub type Config {
  Config(
    definition: Dynamic,
    secret: Dynamic,
    fingerprint: String,
    connection: String,
  )
}

/// How the daemon reads the servers a session's editor supplies: the overlay,
/// and the session's workspace, where an editor's stdio server runs.
pub type Editor {
  Editor(
    servers: editor_mcp.Servers,
    workspace: fn(String) -> Result(String, String),
  )
}

/// Why a server cannot be opened now.
pub type Missing {
  /// No configured server has that name.
  Unknown
  /// The session's editor supplies no server of that name now: it has not
  /// attached since the daemon started, or it no longer supplies it.
  Detached
  /// The server's definition cannot be opened, and why.
  Unusable(reason: String)
}

/// What a subscription reports while it waits for its editor.
pub const detached =
  "the editor does not supply this MCP server now; it resumes when the editor supplies it again"

pub fn missing_text(missing: Missing) -> String {
  case missing {
    Unknown -> "unknown configured MCP server"
    Detached -> detached
    Unusable(reason) -> reason
  }
}

/// How a session's route answers for a server it cannot open: a name its
/// source does not know is `not_found`, so the binding asks the other source.
pub fn refused(missing: Missing, server: String) -> #(String, String) {
  case missing {
    Unknown -> #("not_found", "unknown configured MCP server " <> server)
    // The binding asks the editor's route last, so its answer is what a
    // name neither source knows shows.
    Detached -> #(
      "not_found",
      "MCP server "
        <> server
        <> " is not configured, and this session's editor does not supply it",
    )
    Unusable(reason) -> #("mcp", reason)
  }
}

/// Whether `server` is configured, or its editor supplies one of that name
/// now: the overlay alone, without the session's workspace or a fingerprint.
pub fn is_supplied(server: Origin, editor: Editor) -> Bool {
  case server {
    origin.ConfiguredServer(_) -> True
    origin.EditorServer(name, session) ->
      case editor.servers(session) {
        Some(offered) ->
          list.any(offered, fn(supplied) { supplied.server.name == name })
        None -> False
      }
  }
}

/// `server` as it can be opened now.
pub fn read(server: Origin, editor: Editor) -> Result(Config, Missing) {
  case server {
    origin.ConfiguredServer(name) -> configured(name)
    origin.EditorServer(name, session) -> supplied(name, session, editor)
  }
}

fn configured(server: String) -> Result(Config, Missing) {
  use section <- result.try(
    settings.read_extension_section(settings.home(), "mcp")
    |> result.map_error(Unusable),
  )
  use definitions <- result.try(case dict.get(section, "servers") {
    Error(Nil) -> Error(Unknown)
    Ok(value) ->
      decode.run(value, decode.dict(decode.string, decode.dynamic))
      |> result.replace_error(Unusable("invalid MCP server definitions"))
  })
  use definition <- result.try(
    dict.get(definitions, server) |> result.replace_error(Unknown),
  )
  {
    use enabled <- result.try(
      decode.run(
        definition,
        decode.optional_field("enabled", True, decode.bool, decode.success),
      )
      |> result.replace_error("invalid MCP enabled flag"),
    )
    use <- bool.guard(!enabled, Error("MCP server is disabled"))
    use secret <- result.try(secrets.server(server))
    use _ <- result.try(servers.validate_settings(
      server,
      Some(definition),
      secret,
    ))
    use fingerprint <- result.map(servers.fingerprint(definition, secret))
    Config(definition, secret, fingerprint, fingerprint)
  }
  |> result.map_error(Unusable)
}

/// The server `session`'s editor supplies as `server`, run in the session's
/// workspace with the editor's literal headers or variables.
fn supplied(
  server: String,
  session: String,
  editor: Editor,
) -> Result(Config, Missing) {
  use offered <- result.try(
    editor.servers(session) |> option.to_result(Detached),
  )
  use found <- result.try(
    list.find(offered, fn(supplied) { supplied.server.name == server })
    |> result.replace_error(Detached),
  )
  use workspace <- result.try(
    editor.workspace(session) |> result.map_error(Unusable),
  )
  case
    servers.overlay_candidates(servers.encode_editor([found.server]), workspace)
  {
    Ok([#(_, definition, secret)]) ->
      servers.fingerprint(definition, secret)
      |> result.map(Config(definition, secret, found.endpoint, _))
      |> result.map_error(Unusable)
    _ -> Error(Unusable("the editor's MCP server definition is invalid"))
  }
}

pub fn open(
  server: String,
  config: Config,
  session: Option(client.Identity),
) -> Result(endpoint.Endpoint, client.Failure) {
  endpoint.open(
    server,
    config.definition,
    config.secret,
    endpoint.Owner(process.self()),
    session,
  )
  |> result.map_error(fn(refusal) {
    case refusal {
      endpoint.Unavailable(failure) -> client.Lost(failure.reason)
      endpoint.SignIn(reason) -> client.Unauthorized(reason)
    }
  })
}

/// Opens `server` as `config` reads it for `run`, closing it on either
/// result.
pub fn with_endpoint(
  server: String,
  config: Config,
  session: Option(client.Identity),
  run: fn(endpoint.Endpoint) -> Result(a, String),
) -> Result(a, String) {
  use connection <- result.try(
    open(server, config, session)
    |> result.map_error(events_wire.failure_text),
  )
  let answer =
    albedo_protect.attempt(fn() { run(connection) })
    |> result.unwrap(Error("MCP Events request failed"))
  endpoint.close(connection)
  answer
}

/// Durable Events reservations count paused subscriptions too.
pub fn session_limit() -> settings.Setting(Int) {
  settings.whole(
    "maxEventSubscriptionsPerSession",
    "Events per session",
    "Maximum saved MCP Events subscriptions per session.",
    64,
    1,
    1024,
  )
}

pub fn total_limit() -> settings.Setting(Int) {
  settings.whole(
    "maxEventSubscriptions",
    "Events per daemon",
    "Maximum saved MCP Events subscriptions in this daemon.",
    1024,
    1,
    4096,
  )
}

pub fn limits() -> Result(events_ledger.Limits, String) {
  let decoder = {
    use per_session <- settings.value(session_limit())
    use overall <- settings.value(total_limit())
    decode.success(events_ledger.Limits(per_session, overall))
  }
  settings.load("mcp", decoder, events_ledger.Limits(64, 1024))
}
