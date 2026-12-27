//// Loads a session's capability preferences (`sdk/capabilities`): the
//// global choices in `capabilities.json` under the home's settings lock,
//// with the session's own choices from core's `session_selection` table over
//// them. Core reads them for discovery and selection, and composition hands
//// a preparing extension its session's as `extension.Preparation.preferences`.

import albedo/generated/sql/platform/settings/capability_preferences_sql
import albedo_sdk/capabilities.{type Preferences}
import albedo_sdk/settings_store
import albedo_sdk/storage
import gleam/dict
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// Load one immutable snapshot for a selection operation: unscoped, with
/// every choice enabled, for `None`, and otherwise `home`'s
/// `capabilities.json` with the choices `session` saved, read through
/// `ledger`.
pub fn load(
  home: String,
  scope: Option(#(storage.Storage, String)),
) -> Result(Preferences, String) {
  case scope {
    None -> Ok(capabilities.unscoped())
    Some(#(ledger, session)) -> {
      use bytes <- result.try(settings_store.read_capabilities(home))
      use config <- result.try(
        json.parse_bits(bytes, decode.dynamic)
        |> result.replace_error("invalid capabilities.json"),
      )
      use choices <- result.try(
        storage.reading(ledger, fn(connection) {
          capability_preferences_sql.load(db: connection, session: session)
          |> result.map(
            list.map(_, fn(row) {
              let kind = row.kind
              let key = row.preference_key
              let enabled = row.enabled != 0
              #(#(kind, key), enabled)
            }),
          )
        }),
      )
      Ok(capabilities.scoped(config, dict.from_list(choices)))
    }
  }
}
