//// One opened MCP server: its client, call timeout and configuration.
//// Preparation, dial attempts, watcher probes and settings checks open one
//// here, and every owner closes it with the same bounded wait.

import albedo_clock
import albedo_env/log
import albedo_ext_mcp/catalog/catalogue
import albedo_ext_mcp/client
import albedo_ext_mcp/client/open_failure
import albedo_ext_mcp/configuration/secrets
import albedo_ext_mcp/servers/servers
import albedo_process
import albedo_protect
import albedo_sdk/extension
import albedo_sdk/mcp_check
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Pid}
import gleam/option.{type Option}
import gleam/result

/// How long a close waits for a process to end before killing it, and then
/// for the kill.
pub const close_ms = 2500

pub type Endpoint {
  Endpoint(
    name: String,
    client: client.Client,
    call_timeout: Int,
    config: Dynamic,
  )
}

/// What a server offers: its operations and its summary.
pub type Catalogue =
  #(List(catalogue.Operation), catalogue.Summary)

/// Who a new client's lifetime follows.
pub type Owners {
  /// One process, such as a dial attempt or a probe.
  Owner(Pid)
  /// A cold client watches the preparer and the runtime until a connector
  /// takes it.
  Preparing(extension.PreparationOwner)
}

/// Why a server did not open.
pub type Refusal {
  SignIn(reason: String)
  /// It did not open, or did not list what it offers.
  Unavailable(failure: mcp_check.Failure)
}

/// The lifecycle's points the ownership tests hold or fail: discovery,
/// client ownership transfer, and each connector's start. Production uses
/// `seams()`.
pub type Seams {
  Seams(
    discover: fn(Endpoint) -> Result(Catalogue, Refusal),
    transfer: fn(client.Client, Pid) -> Result(Nil, Nil),
    before_link: fn(String) -> Nil,
    /// The transport a server's client opens over: `servers.transport`, or
    /// for an editor overlay one that keeps the challenges its servers answer.
    transport: fn(String, Dynamic, Dynamic) -> Result(client.Transport, String),
  )
}

pub fn seams() -> Seams {
  Seams(
    discover:,
    transfer: client.transfer,
    before_link: fn(_) { Nil },
    transport: servers.transport,
  )
}

/// Discovery through the catalogue's guarded entrypoint. A list the server
/// refused for want of a sign-in is SignIn; any other failure, a crash on a
/// malformed server value included, is Unavailable for what went wrong. The
/// client's failures come told without what it sent; the reason around them
/// leaves out the values the transport sends.
pub fn discover(endpoint: Endpoint) -> Result(Catalogue, Refusal) {
  catalogue.discover_guarded(
    endpoint.name,
    endpoint.client,
    endpoint.call_timeout,
    endpoint.config,
  )
  |> result.map_error(fn(failure) {
    let unavailable = fn(kind, reason) {
      let sent = client.sent_values(endpoint.client)
      Unavailable(open_failure.new(kind, reason, sent))
    }
    case failure {
      client.Unauthorized(reason) -> SignIn(reason)
      client.Timeout ->
        unavailable(
          mcp_check.TimedOut,
          "the MCP server did not list what it offers in time",
        )
      client.Rejected(_, message) ->
        unavailable(
          mcp_check.Refused,
          "the MCP server refused to list what it offers: " <> message,
        )
      client.Lost(reason) -> unavailable(mcp_check.Unreachable, reason)
      client.Invalid(reason) -> unavailable(mcp_check.Malformed, reason)
    }
  })
}

pub fn pid(endpoint: Endpoint) -> Pid {
  client.pid(endpoint.client)
}

/// Starts `name`'s client for `owners`. A definition that cannot start on
/// this host is Unavailable as Unstartable.
pub fn open(
  name: String,
  config: Dynamic,
  secrets: Dynamic,
  owners: Owners,
  session: Option(client.Identity),
) -> Result(Endpoint, Refusal) {
  open_with(name, config, secrets, owners, session, servers.transport)
}

/// `open` over the transport `seams` make.
pub fn open_through(
  name: String,
  config: Dynamic,
  secrets: Dynamic,
  owners: Owners,
  session: Option(client.Identity),
  seams: Seams,
) -> Result(Endpoint, Refusal) {
  open_with(name, config, secrets, owners, session, seams.transport)
}

/// Starts an unpublished `PATCH /settings/mcp` candidate client so a 401
/// challenge can record `needs_sign_in` before `extensions.json` is written.
pub fn open_candidate(
  name: String,
  config: Dynamic,
  secrets: Dynamic,
  owners: Owners,
  session: Option(client.Identity),
) -> Result(Endpoint, Refusal) {
  open_with(name, config, secrets, owners, session, servers.candidate_transport)
}

fn open_with(
  name: String,
  config: Dynamic,
  secrets: Dynamic,
  owners: Owners,
  session: Option(client.Identity),
  make_transport: fn(String, Dynamic, Dynamic) ->
    Result(client.Transport, String),
) -> Result(Endpoint, Refusal) {
  albedo_protect.attempt(fn() {
    start(name, config, secrets, owners, session, make_transport)
  })
  |> result.unwrap(
    Error(unstartable("albedo could not start a client for this definition")),
  )
}

fn unstartable(reason: String) -> Refusal {
  Unavailable(open_failure.new(mcp_check.Unstartable, reason, []))
}

fn start(
  name: String,
  config: Dynamic,
  secrets: Dynamic,
  owners: Owners,
  session: Option(client.Identity),
  make_transport: fn(String, Dynamic, Dynamic) ->
    Result(client.Transport, String),
) -> Result(Endpoint, Refusal) {
  use #(startup, call) <- result.try(
    servers.timeouts(config)
    |> result.replace_error(unstartable("the MCP server's timeouts are invalid")),
  )
  use transport <- result.try(
    make_transport(name, config, secrets) |> result.map_error(unstartable),
  )
  let withheld = servers.sent(config, secrets)
  let started = case owners {
    Owner(owner) ->
      client.start_for(transport, startup, owner, session, withheld)
    Preparing(owner) ->
      client.start_owned(
        transport,
        startup,
        extension.preparer(owner),
        extension.runtime_owner(owner),
        session,
        withheld,
      )
  }
  case started {
    Ok(connection) -> Ok(Endpoint(name, connection, call, config))
    Error(client.NeedsSignIn(reason)) -> Error(SignIn(reason))
    Error(client.Failed(reason, kind)) ->
      Error(Unavailable(mcp_check.Failure(kind, reason)))
  }
}

/// Starts the server and discovers what it offers. A server whose discovery
/// fails is closed and refused for the reason discovery gave.
pub fn connect(
  name: String,
  config: Dynamic,
  secrets: Dynamic,
  owners: Owners,
  session: Option(client.Identity),
  seams: Seams,
) -> Result(#(Endpoint, Catalogue), Refusal) {
  use endpoint <- result.try(open_through(
    name,
    config,
    secrets,
    owners,
    session,
    seams,
  ))
  case seams.discover(endpoint) {
    Ok(catalogue) -> Ok(#(endpoint, catalogue))
    Error(refusal) -> {
      close(endpoint)
      Error(refusal)
    }
  }
}

/// Whether a configured server opens now, with its saved secrets. The
/// client is closed before this returns.
pub fn probe(
  name: String,
  config: Dynamic,
  session: Option(client.Identity),
) -> Bool {
  case servers.valid_name(name), secrets.server(name) {
    True, Ok(secrets) -> probe_with(name, config, secrets, session)
    _, _ -> False
  }
}

/// Whether a server opens now with `secrets`, such as an editor's literal
/// ones. The client is closed before this returns.
pub fn probe_with(
  name: String,
  config: Dynamic,
  secrets: Dynamic,
  session: Option(client.Identity),
) -> Bool {
  case open(name, config, secrets, Owner(process.self()), session) {
    Ok(endpoint) -> {
      close(endpoint)
      True
    }
    Error(_) -> False
  }
}

/// Asks the client to close and waits for it to end, killing it after
/// `close_ms`. A client that outlives the kill too is logged.
pub fn close(endpoint: Endpoint) -> Nil {
  let pid = pid(endpoint)
  let monitor = process.monitor(pid)
  let down =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
  client.close(endpoint.client)
  case process.selector_receive(down, albedo_clock.delay_ms(close_ms)) {
    Ok(Nil) -> Nil
    Error(Nil) -> {
      albedo_process.unlink_and_kill(pid)
      case process.selector_receive(down, albedo_clock.delay_ms(close_ms)) {
        Ok(Nil) -> Nil
        Error(Nil) ->
          log.error(
            "MCP client cleanup unconfirmed for "
            <> albedo_process.format_pid(pid),
          )
      }
    }
  }
  process.demonitor_process(monitor)
}
