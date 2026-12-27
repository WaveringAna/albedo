//// MCP preparation sequencing: cached versus cold discovery, catalogue
//// bounds, and connector handoff. Clients and connectors own their
//// resources; a prepared bundle is published only after composition adoption.

import albedo_ext_mcp/catalog/catalogue
import albedo_ext_mcp/servers/endpoint.{type Endpoint, type Owners}
import albedo_ext_mcp/servers/servers
import albedo_protect
import albedo_sdk/capabilities
import albedo_sdk/mcp_check
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Preferences =
  capabilities.Preferences

pub type Catalogue =
  endpoint.Catalogue

pub type Save =
  fn(String, String, BitArray) -> Nil

pub type Cache =
  #(fn(String, String) -> Option(BitArray), Save)

pub type Start {
  Check(Catalogue, String, Save)
  Connected(Endpoint, String, Save)
}

pub type Joined =
  #(String, Dynamic, Dynamic, Catalogue, Start)

pub type Failure {
  Unavailable(mcp_check.Failure)
  NeedsSignIn(String)
  Invalid(String)
}

pub type Offline =
  #(String, Dynamic, Failure)

/// Cached catalogues defer transport startup to the connector. Cold discovery
/// must finish and save before its client can enter the bundle.
pub fn join(
  name: String,
  config: Dynamic,
  secrets: Dynamic,
  cache: Cache,
  owners: Owners,
  connect: fn(String, Dynamic, Dynamic, Owners) ->
    Result(#(Endpoint, Catalogue), Failure),
) -> Result(Joined, Failure) {
  use fingerprint <- result.try(
    servers.fingerprint(config, secrets) |> result.map_error(Invalid),
  )
  case catalogue.saved(cache.0(name, fingerprint)) {
    Some(catalogue) ->
      Ok(#(
        name,
        config,
        secrets,
        catalogue,
        Check(catalogue, fingerprint, cache.1),
      ))
    None -> {
      use #(server, catalogue) <- result.try(connect(
        name,
        config,
        secrets,
        owners,
      ))
      use _ <- result.try(save_cold(
        server,
        name,
        fingerprint,
        catalogue,
        cache.1,
      ))
      Ok(#(
        name,
        config,
        secrets,
        catalogue,
        Connected(server, fingerprint, cache.1),
      ))
    }
  }
}

/// An editor's servers in order, joined as configured ones are but without
/// capability preferences: the editor chose them. An invalid one closes
/// those already joined and fails the preparation; one that does not open is
/// offline (ACP session setup: "If a server fails to launch or connect, the
/// Agent SHOULD continue without that server and tell the user").
pub fn overlay(
  candidates: List(#(String, Dynamic, Dynamic)),
  cache: Cache,
  owners: Owners,
  join: fn(String, Dynamic, Dynamic, Cache, Owners) -> Result(Joined, Failure),
) -> Result(#(List(Joined), List(Offline)), String) {
  joining(candidates, [], [], fn(candidate) {
    let #(name, config, secrets) = candidate
    #(
      name,
      config,
      join(name, config, secrets, cache, owners) |> result.map(Some),
    )
  })
  |> result.replace_error("editor MCP servers are invalid")
}

/// Configured servers in order. An invalid one closes those already joined
/// and fails the preparation; an unreachable one is offline.
pub fn configured(
  candidates: List(#(String, Dynamic)),
  preferences: Preferences,
  cache: Cache,
  owners: Owners,
  join: fn(String, Dynamic, Cache, Owners) -> Result(Joined, Failure),
) -> Result(#(List(Joined), List(Offline)), String) {
  joining(candidates, [], [], fn(candidate) {
    let #(name, config) = candidate
    let attempt = case selected(name, config, preferences) {
      Ok(False) -> Ok(None)
      Ok(True) -> join(name, config, cache, owners) |> result.map(Some)
      Error(reason) -> Error(Invalid(reason))
    }
    #(name, config, attempt)
  })
}

/// Each candidate's attempt in order: a server it joins, one it leaves out,
/// or one that does not open and is offline. An invalid one closes those
/// already joined and fails with its reason.
fn joining(
  candidates: List(candidate),
  joined: List(Joined),
  offline: List(Offline),
  attempt: fn(candidate) -> #(String, Dynamic, Result(Option(Joined), Failure)),
) -> Result(#(List(Joined), List(Offline)), String) {
  case candidates {
    [] -> Ok(#(list.reverse(joined), list.reverse(offline)))
    [candidate, ..rest] ->
      case attempt(candidate) {
        #(_, _, Ok(None)) -> joining(rest, joined, offline, attempt)
        #(_, _, Ok(Some(server))) ->
          joining(rest, [server, ..joined], offline, attempt)
        #(_, _, Error(Invalid(reason))) -> {
          close_joined(joined)
          Error(reason)
        }
        #(name, config, Error(failure)) ->
          joining(rest, joined, [#(name, config, failure), ..offline], attempt)
      }
  }
}

/// What a session is told of its servers: how many operations each joined
/// server may serve, by name, within the catalogue bounds; the context, with
/// `sign_in(name, reason)`'s line for each server that needs a sign-in; the
/// servers offline, each with why, and those needing a sign-in; and a warning
/// for each server that lost operations to the bounds.
pub type Described {
  Described(
    limits: Dict(String, Int),
    context: String,
    unavailable: List(#(String, String)),
    sign_in: List(String),
    warnings: List(String),
  )
}

pub fn describe(
  joined: List(Joined),
  offline: List(Offline),
  label: String,
  sign_in: fn(String, String) -> String,
) -> Described {
  let #(catalogues, warnings) =
    list.map(joined, fn(server) { #(server.0, server.3.0, server.3.1) })
    |> catalogue.bounded
  let needing = sign_in_reasons(offline)
  let context =
    list.append(
      catalogue.catalogue_context(label, catalogues),
      list.map(needing, fn(server) { sign_in(server.0, server.1) }),
    )
    |> string.join("\n")
  let unavailable =
    list.filter_map(offline, fn(server) {
      case server.2 {
        Unavailable(failure) -> Ok(#(server.0, failure.reason))
        NeedsSignIn(_) | Invalid(_) -> Error(Nil)
      }
    })
  Described(
    limits: dict.from_list(catalogue.allowances(catalogues)),
    context:,
    unavailable:,
    sign_in: list.map(needing, fn(server) { server.0 }),
    warnings:,
  )
}

/// The session's warning for a server that did not connect, and why.
pub fn unavailable_warning(server: #(String, String)) -> String {
  "MCP server '"
  <> server.0
  <> "' is unavailable ("
  <> server.1
  <> "); its tools join the session once it connects"
}

fn sign_in_reasons(offline: List(Offline)) -> List(#(String, String)) {
  list.filter_map(offline, fn(server) {
    case server.2 {
      NeedsSignIn(reason) -> Ok(#(server.0, reason))
      _ -> Error(Nil)
    }
  })
}

/// Each successful link has acknowledged ownership of its cold client. On
/// failure close those connectors and all clients still awaiting transfer.
pub fn links(
  joined: List(Joined),
  link: fn(Joined) -> Result(connector, String),
  close: fn(List(connector)) -> Nil,
) -> Result(List(connector), String) {
  link_loop(joined, [], link, close)
}

fn link_loop(
  joined: List(Joined),
  linked: List(connector),
  link: fn(Joined) -> Result(connector, String),
  close: fn(List(connector)) -> Nil,
) -> Result(List(connector), String) {
  case joined {
    [] -> Ok(list.reverse(linked))
    [server, ..rest] ->
      case link(server) {
        Ok(connector) -> link_loop(rest, [connector, ..linked], link, close)
        Error(reason) -> {
          close(linked)
          close_joined(joined)
          Error(reason)
        }
      }
  }
}

/// A save that crashes closes the client it would have saved for.
fn save_cold(
  server: Endpoint,
  name: String,
  fingerprint: String,
  catalogue: Catalogue,
  save: Save,
) -> Result(Nil, Failure) {
  case
    albedo_protect.attempt(fn() {
      save(name, fingerprint, catalogue.encode(catalogue))
    })
  {
    Ok(Nil) -> Ok(Nil)
    Error(_) -> {
      endpoint.close(server)
      Error(Invalid("MCP configuration is invalid"))
    }
  }
}

/// Whether a configured server joins this session: enabled in its settings
/// and not turned off among the session's capability choices.
fn selected(
  name: String,
  config: Dynamic,
  preferences: Preferences,
) -> Result(Bool, String) {
  case decode.run(config, decode.dict(decode.dynamic, decode.dynamic)) {
    Error(_) -> Error("MCP configuration is invalid")
    Ok(_) -> {
      let enabled =
        decode.run(config, decode.at(["enabled"], decode.dynamic))
        |> result.unwrap(dynamic.bool(True))
        |> decode.run(decode.bool)
      case enabled, capabilities.enabled(preferences, capabilities.Mcp, name) {
        Ok(True), Ok(True) -> Ok(True)
        Ok(False), _ -> Ok(False)
        _, Ok(False) -> Ok(False)
        _, Error(reason) -> Error(reason)
        Error(_), Ok(True) -> Error("MCP configuration is invalid")
      }
    }
  }
}

/// Closes the cold clients no connector has acknowledged yet.
pub fn close_joined(joined: List(Joined)) -> Nil {
  list.each(joined, fn(server) {
    case server.4 {
      Connected(client, _, _) -> endpoint.close(client)
      Check(..) -> Nil
    }
  })
}
