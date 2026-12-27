//// The editor overlay a session preparation resolves. A session without an
//// ACP marker returns before any ACP session module loads, so ordinary turns
//// leave the ACP stack unloaded. Authorization and stale-catalogue rejection
//// remain with `acp_session` and `acp_attachments`.

import albedo/assembly/acp/acp_attachments
import albedo/assembly/acp/acp_session
import albedo/platform/refusal
import albedo_sdk/editor_mcp
import albedo_sdk/history
import albedo_sdk/storage
import albedo_sdk/store
import gleam/bool
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// Resolve this session's authorized editor MCP overlay, or `None` when
/// absent. Catalogue lookup and save callbacks retain the captured revision,
/// so an old preparation cannot publish into a newer catalogue. Resolution
/// allocates no MCP client. Marker and authorization failures propagate as
/// errors. Preparation reaches this through
/// `extension.Preparation.editor_overlay`.
pub fn resolve(
  ledger: store.Store,
  session: String,
) -> Result(Option(editor_mcp.Overlay), String) {
  use marker <- result.try(history.acp_marker(storage.host(ledger), session))
  use <- bool.guard(option.is_none(marker), Ok(None))
  use overlay <- result.map(
    acp_session.resolve_overlay(marker, session, True)
    |> result.map_error(refusal.explain),
  )
  case overlay {
    None -> None
    Some(overlay) -> {
      let revision = overlay.revision
      let catalogues = overlay.catalogues
      Some(
        editor_mcp.Overlay(
          servers: overlay.servers,
          lookup: fn(server, fingerprint) {
            dict.get(catalogues, #(server, fingerprint)) |> option.from_result
          },
          save: fn(server, fingerprint, catalogue) {
            acp_attachments.save_catalogue(
              session,
              revision,
              server,
              fingerprint,
              catalogue,
            )
          },
          report: acp_attachments.report(session, revision, _),
          challenged: fn(server, challenge) {
            acp_attachments.challenged(session, revision, server, challenge)
          },
        ),
      )
    }
  }
}

/// The servers the session's editor supplies now, each with its endpoint
/// fingerprint, or None while the daemon holds no overlay for it. It reads
/// only the attachment actor: `extension.Startup.editor_servers` is this.
pub fn supplied(session: String) -> Option(List(editor_mcp.Supplied)) {
  acp_attachments.read(session).1
  |> option.map(fn(overlay) {
    list.filter_map(overlay.servers, fn(server) {
      dict.get(overlay.endpoints, server.name)
      |> result.map(editor_mcp.Supplied(server, _))
    })
  })
}
