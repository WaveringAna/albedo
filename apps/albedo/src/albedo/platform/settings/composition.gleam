//// Read-only settings inputs for composition discovery and admission checks.
//// The revision is captured under the per-home settings lock.

import albedo/platform/settings/projection
import albedo_bytes/digest
import albedo_bytes/term_codec
import albedo_sdk/extension
import albedo_sdk/settings_store
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// A hash of the redacted composition groups and their revision counters.
/// Only redacted projections and revision counters reach this public hash.
/// Write-only credentials never contribute their bytes or hashes.
pub fn composition_revision(
  home: String,
  mcp: Option(extension.McpServers),
) -> Result(String, String) {
  use <- settings_store.with_lock(home)
  use <- settings_store.guarded
  let documents =
    ["extensions.json", "capabilities.json", "creds.json"]
    |> list.map(fn(file) { #(file, settings_store.read_dynamic(home, file)) })
    |> dict.from_list
  use groups <- result.try(
    projection.composition_groups(documents, mcp)
    |> result.replace_error("invalid settings composition groups"),
  )
  let revisions = settings_store.read(home, "settings-revisions.json")
  let names = case mcp {
    None -> ["extensions", "capabilities"]
    Some(_) -> ["extensions", "mcp", "capabilities"]
  }
  use selected <- result.map(
    list.try_map(names, fn(name) {
      use group <- result.map(
        dict.get(groups, name)
        |> result.replace_error("missing settings group: " <> name),
      )
      #(
        name,
        group,
        dict.get(revisions, name)
          |> result.unwrap(settings_store.to_dynamic(0)),
      )
    }),
  )
  digest.hex(digest.sha256(term_codec.encode(selected)))
}
