//// ACP transitions serialized by the session actor, independent of HTTP.

import albedo/assembly/acp/acp
import albedo/assembly/acp/acp_attachments
import albedo/platform/refusal.{type Refusal}
import albedo/records/history/conversation
import albedo_sdk/editor_mcp
import albedo_sdk/history
import albedo_sdk/storage
import albedo_sdk/store
import gleam/bool
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result

pub type Candidate {
  Candidate(
    servers: List(editor_mcp.McpServer),
    catalogues: acp_attachments.Catalogues,
    identities: String,
    endpoints: List(acp.Identity),
  )
}

pub type Failure {
  Busy
  AttachmentChanged
  Storage(String)
  Uncertain
  ReloadFailed(String)
}

/// Fingerprinting may read the key from disk and runs before actor publication.
pub fn candidate(
  home: String,
  servers: List(editor_mcp.McpServer),
  catalogues: acp_attachments.Catalogues,
) -> Result(Candidate, String) {
  use identities <- result.try(acp.identities(home, servers))
  use endpoints <- result.map(acp.endpoints(home, servers))
  Candidate(
    servers,
    catalogues,
    acp.encode_identities(identities) |> json.to_string,
    endpoints,
  )
}

/// What the session actor does with an attach's overlay.
pub type Publication {
  /// The overlay is unchanged and already loaded, so even a running turn
  /// keeps it.
  AlreadyCurrent
  /// The change must wait for the idle boundary.
  Refuse
  /// Publish any candidate and reload the runtime.
  Install
}

/// `changed` is whether the attach brings a candidate overlay; `pending` is
/// whether this actor's overlay is not yet loaded (lost in an actor restart
/// or awaiting reload), which forces a reload even when nothing changed.
pub fn publication(changed: Bool, pending: Bool, busy: Bool) -> Publication {
  case changed, pending, busy {
    False, False, _ -> AlreadyCurrent
    _, _, True -> Refuse
    _, _, False -> Install
  }
}

/// Called only inside the idle session actor. Publication waits for a definite
/// outcome before releasing that boundary. Rejection or callee death restores
/// the previous durable requirement; a live callee cannot install it later.
pub fn publish(
  ledger: store.Store,
  id: String,
  digest: acp.Digest,
  generation: Int,
  candidate: Candidate,
) -> Result(Nil, Failure) {
  use previous <- result.try(
    history.acp_marker(storage.host(ledger), id) |> result.map_error(Storage),
  )
  use previous <- result.try(case previous {
    Some(value) -> Ok(value)
    None -> Error(AttachmentChanged)
  })
  use _ <- result.try(
    conversation.set_acp_identities(ledger, id, candidate.identities)
    |> result.map_error(Storage),
  )
  case
    acp_attachments.publish(
      id,
      digest,
      generation,
      candidate.servers,
      candidate.catalogues,
      candidate.endpoints,
    )
  {
    Ok(Ok(_)) -> Ok(Nil)
    _ -> {
      use _ <- result.try(
        conversation.set_acp_identities(ledger, id, previous)
        |> result.map_error(Storage),
      )
      Error(AttachmentChanged)
    }
  }
}

/// ACP turns require their editor overlay, not a live writer attachment.
pub fn ready(
  ledger: store.Store,
  id: String,
  enabled: Bool,
) -> Result(Nil, Refusal) {
  use marker <- result.try(
    history.acp_marker(storage.host(ledger), id) |> refusal.storage,
  )
  case marker, enabled {
    None, _ | _, False -> Ok(Nil)
    Some(identities), True -> {
      let #(view, overlay) = acp_attachments.read(id)
      case view.readiness, overlay {
        acp_attachments.ReattachRequired, _ ->
          Error(refusal.OverlayReattachRequired)
        _, None if identities != "[]" -> Error(refusal.OverlayReattachRequired)
        acp_attachments.ReloadPending, _ -> Error(refusal.OverlayReloadFailed)
        acp_attachments.Ready, _ -> Ok(Nil)
      }
    }
  }
}

/// Resolve an ACP session's editor overlay when its extension is enabled.
pub fn resolve_overlay(
  marker: Option(String),
  id: String,
  enabled: Bool,
) -> Result(Option(acp_attachments.Overlay), Refusal) {
  use <- bool.guard(when: !enabled, return: Ok(None))
  case marker {
    None -> Ok(None)
    Some(identities) ->
      case acp_attachments.read(id).1 {
        None if identities != "[]" -> Error(refusal.OverlayReattachRequired)
        overlay -> Ok(overlay)
      }
  }
}

/// Called at the session actor's cancellation transition, after any queue delay.
/// Operator-wide stop is a separate operation and does not use this check.
pub fn authorize_cancellation(
  ledger: store.Store,
  id: String,
  token: Option(acp.Digest),
) -> Result(Nil, Refusal) {
  use marker <- result.try(
    history.acp_marker(storage.host(ledger), id) |> refusal.storage,
  )
  case marker, token {
    None, _ -> Ok(Nil)
    Some(_), Some(digest) ->
      case acp_attachments.holds(id, digest) {
        True -> Ok(Nil)
        False -> Error(refusal.AttachmentLost)
      }
    _, _ -> Error(refusal.AttachmentLost)
  }
}
