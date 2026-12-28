//// ACP attachments over HTTP, and the ownership rule they impose: an ACP
//// session takes input only from the connection that holds its attachment.
//// Its holder may also compact that session; other clients cannot change how
//// it executes. Reads, stops, and deletion stay open to every client.
//// See robot-docs/acp.md.

import albedo/assembly/acp/acp
import albedo/assembly/acp/acp_attachments
import albedo/assembly/acp/acp_session
import albedo/http/connections/http_auth
import albedo/http/http_api
import albedo/observation/session_activity
import albedo/platform/bus/bus
import albedo/platform/refusal
import albedo/records/storage/operations
import albedo/records/storage/sessions/session_lookup
import albedo/runtime
import albedo/session
import albedo/session/registry.{type Config, type Message}
import albedo/workspace/locations
import albedo_bytes/scalars
import albedo_sdk/editor_mcp
import albedo_sdk/extension
import albedo_sdk/history
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/location
import albedo_sdk/mcp_check
import albedo_sdk/storage
import albedo_sdk/store
import albedo_wire/auth as wire_auth
import albedo_wire/common
import albedo_wire/sessions as wire_sessions
import albedo_wire_params as params
import albedo_wire_router as router
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import mist

fn owned() -> sdk_http_api.Failure {
  refusal.failure(refusal.AcpOwned)
}

fn not_acp() -> sdk_http_api.Failure {
  refusal.failure(refusal.NotAcpSession)
}

fn lost() -> sdk_http_api.Failure {
  refusal.failure(refusal.AttachmentLost)
}

fn ledger(
  registry: Subject(Message),
) -> Result(store.Store, sdk_http_api.Failure) {
  registry.host(registry)
  |> result.map(runtime.ledger)
  |> result.map_error(refusal.failure)
}

/// Refuse a change to how an ACP session executes.
pub fn guard(
  registry: Subject(Message),
  id: String,
) -> Result(Nil, sdk_http_api.Failure) {
  use ledger <- result.try(ledger(registry))
  case history.acp_marker(storage.host(ledger), id) {
    Ok(Some(_)) -> Error(owned())
    Ok(None) -> Ok(Nil)
    Error(reason) -> Error(refusal.unavailable(reason))
  }
}

/// A change the editor that holds an ACP session may make, such as
/// compaction or fast mode. Other clients keep the ordinary ownership refusal,
/// and a token that no longer holds the attachment is refused as lost.
pub fn guard_unless_holder(
  registry: Subject(Message),
  id: String,
  req: request.Request(a),
) -> Result(Nil, sdk_http_api.Failure) {
  use ledger <- result.try(ledger(registry))
  case history.acp_marker(storage.host(ledger), id) {
    Ok(Some(_)) -> {
      use token <- result.try(http_api.attachment_token(req))
      case token {
        Some(digest) ->
          case acp_attachments.holds(id, digest) {
            True -> Ok(Nil)
            False -> Error(lost())
          }
        None -> Error(owned())
      }
    }
    Ok(None) -> Ok(Nil)
    Error(reason) -> Error(refusal.unavailable(reason))
  }
}

/// Input to an ACP session must be an ACP prompt from the attachment's
/// holder; an ACP prompt to any other session is refused.
pub fn guard_input(
  marker: Option(String),
  id: String,
  input: http_api.Input,
  token: Option(acp.Digest),
) -> Result(Nil, sdk_http_api.Failure) {
  case marker, input, token {
    None, http_api.AcpPromptInput(..), _ -> Error(not_acp())
    None, _, _ -> Ok(Nil)
    Some(_), http_api.AcpPromptInput(..), Some(digest) ->
      case acp_attachments.holds(id, digest) {
        True -> Ok(Nil)
        False -> Error(lost())
      }
    Some(_), _, _ -> Error(owned())
  }
}

/// A full, read-only snapshot of the checklist ACP exposes as its plan.
pub fn plan(
  registry: Subject(Message),
  id: String,
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    let ledger = runtime.ledger(host)
    use marker <- result.try(
      history.acp_marker(storage.host(ledger), id)
      |> result.map_error(refusal.unavailable),
    )
    use _ <- result.try(case marker {
      Some(_) -> Ok(Nil)
      None -> Error(not_acp())
    })
    use entries <- result.try(
      extension.acp_plan(runtime.installed(host), ledger, id)
      |> result.map_error(refusal.unavailable),
    )
    // Readers supply opaque JSON, including additional plugin properties.
    Ok(sdk_http_api.reply(
      200,
      wire_sessions.encode_acp_plan(wire_sessions.ACPPlan(
        items: entries,
        extra_properties: dict.new(),
      )),
    ))
  }
  http_api.answer(outcome)
}

/// The `acp` member of a session listing, present only for ACP sessions.
pub fn listed_state(id: String) -> wire_sessions.ACPState {
  let #(view, _) = acp_attachments.read(id)
  state(view, None)
}

/// The `acp` member of a session's own representation, present only for ACP
/// sessions: with the MCP servers its editor supplied, whether each opened
/// at the session's last preparation and, for an HTTP one the editor gave no
/// `Authorization` header, where its sign-in for `workspace`, the session's,
/// stands, which the installed `EditorMcpPlugin` reads.
pub fn resource_state(
  installed: List(extension.Extension),
  id: String,
  workspace: String,
) -> wire_sessions.ACPState {
  let #(view, overlay) = acp_attachments.read(id)
  let sign_ins = extension.editor_sign_ins(installed)
  let servers = case overlay {
    Some(overlay) ->
      list.map(overlay.servers, server_state(_, overlay, workspace, sign_ins))
    None -> []
  }
  state(view, Some(servers))
}

fn state(
  view: acp_attachments.View,
  servers: Option(List(wire_sessions.ACPMCPServerState)),
) -> wire_sessions.ACPState {
  wire_sessions.ACPState(
    attachment: case view.attached {
      True -> wire_sessions.ACPStateAttachmentAttached
      False -> wire_sessions.ACPStateAttachmentDetached
    },
    mcp_servers: servers,
  )
}

/// One editor server as clients see it: an HTTP server's origin without its
/// path, query or user information, whether it opened, and its sign-in
/// unless the editor gave it an `Authorization` header.
fn server_state(
  server: editor_mcp.McpServer,
  overlay: acp_attachments.Overlay,
  workspace: String,
  sign_ins: Option(extension.EditorSignIns),
) -> wire_sessions.ACPMCPServerState {
  let unopened =
    option.then(overlay.unopened, fn(unopened) {
      dict.get(unopened, server.name) |> option.from_result
    })
  let availability = availability(overlay.unopened, unopened)
  case server {
    editor_mcp.McpServer(name:, ..) ->
      wire_sessions.ACPMCPServerState(
        name:,
        kind: wire_sessions.ACPMCPServerStateKindStdio,
        origin: None,
        auth: None,
        availability:,
      )
    editor_mcp.HttpServer(name:, url:, headers:) ->
      wire_sessions.ACPMCPServerState(
        name:,
        kind: wire_sessions.ACPMCPServerStateKindHttp,
        origin: editor_mcp.origin(url),
        auth: case authorised(headers), sign_ins {
          False, Some(sign_ins) ->
            Some(server_auth(
              sign_ins.status(workspace, url),
              unopened,
              workspace,
            ))
          _, _ -> None
        },
        availability:,
      )
  }
}

/// Whether a server opened: unknown before the session prepares with the
/// overlay, else open unless the preparation said why it did not.
fn availability(
  reported: Option(Dict(String, editor_mcp.Unopened)),
  unopened: Option(editor_mcp.Unopened),
) -> wire_sessions.ACPMCPServerAvailability {
  let unavailable = fn(kind, reason) {
    wire_sessions.ACPMCPServerAvailability(
      wire_sessions.ACPMCPServerAvailabilityStateUnavailable,
      Some(kind),
      Some(scalars.take(reason, 256)),
    )
  }
  case reported, unopened {
    None, _ ->
      wire_sessions.ACPMCPServerAvailability(
        wire_sessions.ACPMCPServerAvailabilityStateUnknown,
        None,
        None,
      )
    Some(_), None ->
      wire_sessions.ACPMCPServerAvailability(
        wire_sessions.ACPMCPServerAvailabilityStateOpen,
        None,
        None,
      )
    Some(_), Some(editor_mcp.NeedsSignIn(reason)) ->
      unavailable(wire_sessions.ACPMCPServerAvailabilityKindSignIn, reason)
    Some(_), Some(editor_mcp.Unavailable(mcp_check.Failure(kind, reason))) ->
      unavailable(failure_kind(kind), reason)
  }
}

fn failure_kind(
  kind: mcp_check.Kind,
) -> wire_sessions.ACPMCPServerAvailabilityKind {
  case kind {
    mcp_check.Unstartable ->
      wire_sessions.ACPMCPServerAvailabilityKindUnstartable
    mcp_check.Unreachable ->
      wire_sessions.ACPMCPServerAvailabilityKindUnreachable
    mcp_check.TimedOut -> wire_sessions.ACPMCPServerAvailabilityKindTimeout
    mcp_check.Refused -> wire_sessions.ACPMCPServerAvailabilityKindRefused
    mcp_check.Malformed -> wire_sessions.ACPMCPServerAvailabilityKindMalformed
    mcp_check.Incompatible ->
      wire_sessions.ACPMCPServerAvailabilityKindIncompatible
  }
}

/// A server's sign-in for `workspace`: as its stored sign-in stands, else
/// needed when the last preparation found it asking for one. A sign-in made
/// since that preparation is signed in, though the server opens only at the
/// next. Any stored record, with tokens or not, can be signed out of. A
/// server albedo does not sign in to here says why, whatever it asked.
fn server_auth(
  stored: extension.EditorSignIn,
  unopened: Option(editor_mcp.Unopened),
  workspace: String,
) -> wire_sessions.ACPMCPServerAuth {
  let issuer = case stored {
    extension.EditorNeedsSignIn(issuer:, ..)
    | extension.EditorSignedIn(issuer:) -> issuer
    extension.EditorNoSignIn | extension.EditorSignInUnavailable(..) -> None
  }
  let kept = case stored {
    extension.EditorNeedsSignIn(..) | extension.EditorSignedIn(..) -> True
    extension.EditorNoSignIn | extension.EditorSignInUnavailable(..) -> False
  }
  case stored, unopened {
    extension.EditorSignInUnavailable(reason), _ ->
      wire_sessions.ACPMCPServerAuth(
        wire_sessions.ACPMCPServerAuthStateUnavailable,
        None,
        Some(scalars.take(reason, 256)),
        workspace,
        False,
      )
    extension.EditorSignedIn(..), _ ->
      wire_sessions.ACPMCPServerAuth(
        wire_sessions.ACPMCPServerAuthStateSignedIn,
        issuer,
        None,
        workspace,
        kept,
      )
    extension.EditorNeedsSignIn(reason:, ..), _
    | _, Some(editor_mcp.NeedsSignIn(reason))
    ->
      wire_sessions.ACPMCPServerAuth(
        wire_sessions.ACPMCPServerAuthStateNeedsSignIn,
        issuer,
        Some(scalars.take(reason, 256)),
        workspace,
        kept,
      )
    extension.EditorNoSignIn, _ ->
      wire_sessions.ACPMCPServerAuth(
        wire_sessions.ACPMCPServerAuthStateNone,
        None,
        None,
        workspace,
        False,
      )
  }
}

/// `PUT /sessions/{id}/acp-mcp-sign-ins/{login_id}`: start the sign-in of
/// the session's editor server the body names, for the session's workspace,
/// and answer as `PUT /auth/logins` does. The client names the server and
/// never sees its URL; this is the only way such a sign-in starts.
pub fn sign_in(
  config: Config,
  registry: Subject(Message),
  id: String,
  login_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use asked <- result.try(sdk_http_api.schema_body(
      req,
      wire_auth.acpmcp_sign_in_request_decoder(),
    ))
    let flow =
      option.unwrap(asked.flow, wire_auth.ACPMCPSignInRequestFlowBrowser)
      |> wire_auth.acpmcp_sign_in_request_flow_to_string
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use target <- result.try(sign_in_target(
      runtime.ledger(host),
      id,
      asked.server,
    ))
    use sign_ins <- result.try(sign_ins(runtime.installed(host)))
    let unavailable = fn(reason) {
      refusal.failure(refusal.SignInUnavailable(reason))
    }
    use start <- result.try(
      sign_ins.start(target) |> result.map_error(unavailable),
    )
    http_auth.start_resolved(
      config,
      registry,
      login_id,
      start.provider,
      flow,
      fn() { start.resolve() |> result.map_error(unavailable) },
    )
  }
  http_api.answer(outcome)
}

/// `DELETE /sessions/{id}/acp-mcp-servers/{name}/sign-in`: drop the sign-in
/// the session's editor server `name` uses, the one for the session's
/// workspace and the server's URL.
pub fn sign_out(
  registry: Subject(Message),
  id: String,
  name: String,
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use _ <- result.try(signed_out(
      runtime.ledger(host),
      runtime.installed(host),
      id,
      name,
    ))
    Ok(sdk_http_api.no_content())
  }
  http_api.answer(outcome)
}

/// Drops the sign-in of ACP session `id`'s editor server `name`, which
/// every session of its workspace whose editor supplies that URL shares. The
/// sessions of the workspace with a server at the URL's origin, a superset
/// of those, forget the challenge their overlays kept, and their
/// representations are stale when there was a sign-in. Internal: public for
/// acp_attachments_test.
@internal
pub fn signed_out(
  ledger: store.Store,
  installed: List(extension.Extension),
  id: String,
  name: String,
) -> Result(Nil, sdk_http_api.Failure) {
  use target <- result.try(sign_in_target(ledger, id, name))
  use sign_ins <- result.try(sign_ins(installed))
  use removed <- result.try(
    sign_ins.sign_out(target.workspace, target.url)
    |> result.map_error(refusal.unavailable),
  )
  let sharing = [#(id, name), ..sharing(ledger, id, target)]
  list.each(sharing, fn(server) {
    acp_attachments.unchallenged(server.0, server.1)
  })
  case removed {
    True -> {
      let sessions = list.unique(list.map(sharing, fn(server) { server.0 }))
      bus.invalidate(
        list.map(sessions, fn(id) { router.path(router.GetSession(id)) }),
        sessions,
        False,
      )
    }
    False -> Nil
  }
  Ok(Nil)
}

/// The other sessions of `target`'s workspace whose editors supply an HTTP
/// server at its URL's origin, with each server's name.
fn sharing(
  ledger: store.Store,
  id: String,
  target: editor_mcp.SignInTarget,
) -> List(#(String, String)) {
  let host = storage.host(ledger)
  case editor_mcp.origin(target.url) {
    None -> []
    Some(origin) ->
      acp_attachments.at_origin(origin)
      |> list.filter(fn(server) {
        let workspace =
          session_lookup.info(host, server.0)
          |> result.map(fn(info) { info.cwd })
        server.0 != id && workspace == Ok(target.workspace)
      })
  }
}

fn sign_ins(
  installed: List(extension.Extension),
) -> Result(extension.EditorSignIns, sdk_http_api.Failure) {
  extension.editor_sign_ins(installed)
  |> option.to_result(refusal.unavailable(
    "no installed extension signs in to editor MCP servers",
  ))
}

/// The sign-in of ACP session `id`'s editor server `name`: the session's
/// workspace, the server's URL and the last challenge it answered with.
/// Refused for a server the session's editor did not supply, a stdio one, or
/// one the editor gave an `Authorization` header. Internal: public for
/// acp_attachments_test.
@internal
pub fn sign_in_target(
  ledger: store.Store,
  id: String,
  name: String,
) -> Result(editor_mcp.SignInTarget, sdk_http_api.Failure) {
  use identities <- result.try(marked(ledger, id))
  let #(_, overlay) = acp_attachments.read(id)
  use #(servers, challenges) <- result.try(case overlay, identities {
    Some(overlay), _ -> Ok(#(overlay.servers, overlay.challenges))
    None, "[]" -> Ok(#([], dict.new()))
    None, _ -> Error(refusal.failure(refusal.OverlayReattachRequired))
  })
  use info <- result.try(
    session_lookup.info(storage.host(ledger), id)
    |> result.map_error(refusal.failure),
  )
  case list.find(servers, fn(server) { server.name == name }) {
    Error(Nil) -> Error(refusal.failure(refusal.EditorServerUnknown(name)))
    Ok(editor_mcp.McpServer(..)) ->
      Error(
        refusal.failure(refusal.EditorServerSignsInElsewhere(
          name,
          "it runs over stdio",
        )),
      )
    Ok(editor_mcp.HttpServer(url:, headers:, ..)) ->
      case authorised(headers) {
        True ->
          Error(
            refusal.failure(refusal.EditorServerSignsInElsewhere(
              name,
              "the editor gives its credentials",
            )),
          )
        False ->
          Ok(editor_mcp.SignInTarget(
            info.cwd,
            url,
            dict.get(challenges, name) |> option.from_result,
          ))
      }
  }
}

/// Whether the editor gave a server an `Authorization` header, which
/// disables its sign-in.
fn authorised(headers: List(editor_mcp.Header)) -> Bool {
  list.any(headers, fn(header) {
    string.lowercase(header.name) == "authorization"
  })
}

/// Remove an attachment this request created when installing it failed, so
/// a failed attach leaves no writer behind. A reattach keeps the attachment
/// the connection already held. A published overlay stays: it is
/// consistent on its own, as after a release. Internal: public for
/// acp_attachments_test.
@internal
pub fn abandon_on_error(
  outcome: Result(a, sdk_http_api.Failure),
  id: String,
  digest: acp.Digest,
  created: Bool,
) -> Result(a, sdk_http_api.Failure) {
  case outcome, created {
    Error(_), True -> {
      let _released = acp_attachments.release(id, digest)
      outcome
    }
    _, _ -> outcome
  }
}

/// The identities an ACP session requires, or the reason it cannot be
/// attached.
fn marked(
  ledger: store.Store,
  id: String,
) -> Result(String, sdk_http_api.Failure) {
  case history.acp_marker(storage.host(ledger), id) {
    Ok(Some(identities)) -> Ok(identities)
    Ok(None) ->
      case session_lookup.info(storage.host(ledger), id) {
        Ok(_) -> Error(not_acp())
        Error(reason) -> Error(refusal.failure(reason))
      }
    Error(reason) -> Error(refusal.unavailable(reason))
  }
}

/// Install the attachment and overlay a creation request asked for, before
/// the session first prepares. A recovered creation never reinstalls them.
pub fn install_created(
  ledger: store.Store,
  home: String,
  id: String,
  digest: acp.Digest,
  servers: List(editor_mcp.McpServer),
  catalogues: acp_attachments.Catalogues,
) -> Result(Nil, sdk_http_api.Failure) {
  use #(_, generation) <- result.try(take_attachment(ledger, id, digest))
  case servers {
    [] -> Ok(Nil)
    _ -> {
      use endpoints <- result.try(
        acp.endpoints(home, servers) |> result.map_error(refusal.unavailable),
      )
      case
        acp_attachments.publish(
          id,
          digest,
          generation,
          servers,
          catalogues,
          endpoints,
        )
      {
        Ok(Ok(_)) -> Ok(Nil)
        _ -> Error(overlay_failed("the overlay could not be installed"))
      }
    }
  }
  |> result.map(fn(_) { acp_attachments.reloaded(id) })
  |> abandon_on_error(id, digest, True)
}

fn take_attachment(
  ledger: store.Store,
  id: String,
  digest: acp.Digest,
) -> Result(#(acp_attachments.Lease, Int), sdk_http_api.Failure) {
  case acp_attachments.attach(ledger, id, digest) {
    Ok(Ok(attached)) -> Ok(attached)
    Ok(Error(acp_attachments.AttachmentHeld)) -> Error(held())
    Ok(Error(acp_attachments.SessionUnavailable(reason))) ->
      Error(refusal.failure(reason))
    Error(reason) -> Error(refusal.failure(refusal.DaemonUnavailable(reason)))
  }
}

fn overlay_failed(detail: String) -> sdk_http_api.Failure {
  refusal.failure(refusal.McpOverlayFailed(detail))
}

/// Resolve the editor servers against the installed MCP settings contribution.
pub fn resolve_servers(
  installed: List(extension.Extension),
  servers: List(editor_mcp.McpServer),
) -> Result(List(editor_mcp.McpServer), sdk_http_api.Failure) {
  use configured <- result.try(
    case extension.mcp_servers(installed) {
      Some(configured) -> configured.names()
      None -> Ok([])
    }
    |> result.map_error(fn(reason) {
      refusal.failure(refusal.DaemonUnavailable(reason))
    }),
  )
  acp.resolve_servers(servers, configured)
  |> result.map_error(fn(rejection) {
    case rejection {
      acp.Invalid(detail) -> sdk_http_api.invalid(detail)
      acp.Conflict(detail) ->
        refusal.failure(refusal.McpOverlayConflict(detail))
    }
  })
}

/// Start each effective server once before publishing the overlay.
pub fn probe_overlay(
  installed: List(extension.Extension),
  servers: List(editor_mcp.McpServer),
  workspace: String,
) -> Result(acp_attachments.Catalogues, sdk_http_api.Failure) {
  case servers {
    [] -> Ok([])
    _ ->
      case extension.editor_mcp_probe(installed) {
        Some(probe) -> probe(servers, workspace)
        None -> Error("no installed extension starts editor MCP servers")
      }
      |> result.map_error(overlay_failed)
  }
}

fn held() -> sdk_http_api.Failure {
  refusal.failure(refusal.AttachmentHeld)
}

pub fn attach(
  config: Config,
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use headers <- result.try(sdk_http_api.decode_headers(
      req,
      params.decode_attach_acp_session_headers,
    ))
    use digest <- result.try(http_api.attachment_digest(
      headers.albedo_attachment_token,
    ))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    let ledger = runtime.ledger(host)
    use identities <- result.try(marked(ledger, id))
    use attach <- result.try(http_api.acp_attach(req))
    use info <- result.try(
      session_lookup.info(storage.host(ledger), id)
      |> result.map_error(refusal.failure),
    )
    use _ <- result.try(
      case
        locations.workspace(attach.workspace)
        |> result.map(location.to_string)
      {
        Ok(workspace) if workspace == info.cwd -> Ok(Nil)
        _ -> Error(refusal.failure(refusal.WorkspaceMismatch))
      },
    )
    use worker <- result.try(
      registry.lookup(registry, id) |> result.map_error(refusal.failure),
    )
    let #(view, installed) = acp_attachments.read(id)
    use _ <- result.try(
      case view.attached && !acp_attachments.holds(id, digest) {
        True -> Error(held())
        False -> Ok(Nil)
      },
    )
    let extensions = runtime.installed(host)
    use servers <- result.try(resolve_servers(extensions, attach.servers))
    // A missing overlay (lost in a restart) counts as a change, so the
    // editor's servers come back with this attach.
    let changed = case installed {
      Some(overlay) -> !acp.same_overlay(overlay.servers, servers)
      None -> identities != "[]" || servers != []
    }
    use catalogues <- result.try(case changed {
      False -> Ok([])
      True -> {
        use capture <- result.try(
          session.capture(worker) |> result.map_error(refusal.failure),
        )
        case capture.status.run_id, capture.status.phase {
          None, session_activity.Idle ->
            probe_overlay(extensions, servers, info.cwd)
          _, _ ->
            Error(
              refusal.failure(refusal.Busy(
                "the MCP servers can change only while no turn runs",
              )),
            )
        }
      }
    })
    use candidate <- result.try(case changed {
      False -> Ok(None)
      True ->
        acp_session.candidate(config.home, servers, catalogues)
        |> result.map(Some)
        |> result.map_error(refusal.unavailable)
    })
    let created = !acp_attachments.holds(id, digest)
    use #(lease, generation) <- result.try(take_attachment(ledger, id, digest))
    use warnings <- result.try(
      publish_overlay_and_reload(worker, #(digest, generation), candidate)
      |> abandon_on_error(id, digest, created),
    )
    use capture <- result.try(
      session.capture(worker)
      |> result.map_error(refusal.failure)
      |> abandon_on_error(id, digest, created),
    )
    use active_turn <- result.try(
      active_turn(ledger, capture) |> abandon_on_error(id, digest, created),
    )
    Ok(sdk_http_api.reply(
      200,
      encode_attachment(id, lease, active_turn, capture, warnings),
    ))
  }
  http_api.answer(outcome)
}

/// The attach answer. Of the reload's `warnings`, the first 64 are kept, each
/// cut to 4 KiB, as the contract bounds them.
fn encode_attachment(
  id: String,
  lease: acp_attachments.Lease,
  active_turn: Option(wire_sessions.ACPActiveTurn),
  capture: session.Capture,
  warnings: List(String),
) -> json.Json {
  let pending =
    list.filter_map(capture.pending_inputs, fn(input) {
      case input.kind {
        operations.AcpPrompt -> Ok(input.id)
        _ -> Error(Nil)
      }
    })
  wire_sessions.encode_acp_attachment(wire_sessions.ACPAttachment(
    session_id: id,
    lease: wire_sessions.ACPLease(
      heartbeat_ms: lease.heartbeat_ms,
      lease_ms: lease.lease_ms,
    ),
    cursor: wire_sessions.Cursor(
      generation: capture.cursor.generation,
      sequence: capture.cursor.sequence,
    ),
    active_turn:,
    pending_input_ids: pending,
    output_boundaries: list.map(capture.active_output, fn(output) {
      wire_sessions.ACPOutputBoundary(
        live_id: output.message_id,
        utf8_bytes: output.bytes,
      )
    }),
    history_cutoff: capture.history_high_water,
    warnings: list.take(warnings, 64)
      |> list.map(scalars.take_bytes(_, 4096)),
  ))
}

/// Preparation and key access finish before publication; the actor keeps the
/// idle boundary until reload settles. The answer is the reload's warnings.
fn publish_overlay_and_reload(
  worker: session.Session,
  attachment: #(acp.Digest, Int),
  candidate: Option(acp_session.Candidate),
) -> Result(List(String), sdk_http_api.Failure) {
  let #(digest, generation) = attachment
  session.publish_acp_overlay(worker, digest, generation, candidate)
  |> result.map_error(fn(failure) {
    case failure {
      acp_session.Busy ->
        refusal.failure(refusal.Busy(
          "the MCP servers can change only while no turn runs",
        ))
      acp_session.AttachmentChanged ->
        overlay_failed("the attachment changed while the overlay was prepared")
      acp_session.Storage(reason) -> refusal.unavailable(reason)
      acp_session.Uncertain -> refusal.failure(refusal.OverlayUpdateUncertain)
      acp_session.ReloadFailed(reason) ->
        refusal.failure(refusal.OverlayReloadUnavailable(reason))
    }
  })
}

/// The running turn at capture, with the membership committed before it started.
fn active_turn(
  ledger: store.Store,
  capture: session.Capture,
) -> Result(Option(wire_sessions.ACPActiveTurn), sdk_http_api.Failure) {
  case capture.status.run_id {
    None -> Ok(None)
    Some(run_id) -> {
      use members <- result.try(
        operations.turn_inputs(ledger, run_id)
        |> result.map_error(refusal.unavailable),
      )
      let acp_input =
        list.find_map(members, fn(member) {
          case member.1 {
            operations.AcpPrompt -> Ok(member.0)
            _ -> Error(Nil)
          }
        })
        |> option.from_result
      Ok(
        Some(wire_sessions.ACPActiveTurn(
          turn_id: run_id,
          acp_input_id: acp_input,
        )),
      )
    }
  }
}

pub fn renew(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use headers <- result.try(sdk_http_api.decode_headers(
      req,
      params.decode_renew_acp_session_headers,
    ))
    use digest <- result.try(http_api.attachment_digest(
      headers.albedo_attachment_token,
    ))
    use _ <- result.try(sdk_http_api.schema_body(
      req,
      common.empty_request_decoder(),
    ))
    use ledger <- result.try(ledger(registry))
    use _ <- result.try(marked(ledger, id))
    case acp_attachments.renew(id, digest) {
      Ok(Ok(_)) -> Ok(sdk_http_api.no_content())
      Ok(Error(Nil)) -> Error(lost())
      Error(reason) -> Error(refusal.failure(refusal.DaemonUnavailable(reason)))
    }
  }
  http_api.answer(outcome)
}

pub fn release(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use headers <- result.try(sdk_http_api.decode_headers(
      req,
      params.decode_release_acp_session_headers,
    ))
    use digest <- result.try(http_api.attachment_digest(
      headers.albedo_attachment_token,
    ))
    use ledger <- result.try(ledger(registry))
    use _ <- result.try(marked(ledger, id))
    use _ <- result.try(
      acp_attachments.release(id, digest)
      |> result.map_error(fn(reason) {
        refusal.failure(refusal.DaemonUnavailable(reason))
      }),
    )
    Ok(sdk_http_api.no_content())
  }
  http_api.answer(outcome)
}
