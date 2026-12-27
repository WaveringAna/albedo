//// Provider extensions Albedo shipped once and no longer has. A saved
//// profile that names one is kept as it was saved, with its credentials and
//// tables: nothing reads them. This module only says so, in the place
//// where the profile would otherwise fail as if no provider handled it.

import gleam/list
import gleam/option.{type Option, None, Some}

/// Each removed extension, and what to do in its place.
const extensions = [
  #(
    "antigravity",
    "It signed in as the Antigravity IDE, which Google acts against. To run Gemini through Google's own Antigravity CLI, add a coding agent profile for `agy` (extension `acp`): /accounts in the terminal, or providers in the web client's settings.",
  ),
]

/// What to tell someone whose profile `profile` names `extension`, when
/// Albedo no longer has that extension: `installed` names the ones it has.
/// None for any other extension.
pub fn notice(
  installed: List(String),
  profile: String,
  extension: String,
) -> Option(String) {
  case
    list.key_find(extensions, extension),
    list.contains(installed, extension)
  {
    Ok(instead), False ->
      Some(
        "profile "
        <> profile
        <> " uses the "
        <> extension
        <> " extension, which Albedo no longer has. "
        <> instead
        <> " The profile and its saved sign-in are kept as they are; choose another profile for this session.",
      )
    _, _ -> None
  }
}
