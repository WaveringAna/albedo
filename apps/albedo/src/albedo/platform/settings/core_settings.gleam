//// The sections of extensions.json the daemon declares itself. They are
//// listed, checked and saved beside what installed extensions declare, and
//// no extension may take their names.

import albedo/platform/settings/family_limits
import albedo/platform/settings/repetition
import albedo_sdk/extension
import albedo_sdk/network
import albedo_sdk/settings
import albedo_sdk/settings/declared
import gleam/list

fn declared() -> List(declared.Declared) {
  [
    declared.Declared(
      "How many agents a session may keep open, and how deep they may nest.",
      settings.declaration(family_limits.section()),
    ),
    declared.Declared(
      "When the model is told it seems to repeat the same calls step after step.",
      settings.declaration(repetition.section()),
    ),
    declared.Declared(
      "Where outbound connections go: directly, or through a SOCKS5 or HTTP proxy, for everything or per service.",
      settings.declaration(network.section()),
    ),
  ]
}

/// The section names the daemon owns. Extension install refuses an extension
/// with one of these names.
pub fn names() -> List(String) {
  list.map(declared(), fn(entry) { entry.declaration.section })
}

/// Every declared settings section: the daemon's own, then each installed
/// extension's in registry order.
pub fn all(installed: List(extension.Extension)) -> List(declared.Declared) {
  list.append(declared(), extension.settings_sections(installed))
}
