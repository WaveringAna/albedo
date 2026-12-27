//// Banned third-party/stdlib wrapper bypasses (`albedo_banned_stdlib`):
//// first-party runtime sources (`apps/*/src/`, `packages/*/src/`,
//// `extensions/*/src/`) must use Albedo's owning wrappers instead of
//// importing `simplifile`, `gleam/httpc`, or `envoy` directly.
//// Tooling under `tools/` is outside `layout.is_source` and stays allowed.

import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/bool
import gleam/list
import glinter/rule

const name = "albedo_banned_stdlib"

const banned_modules = [
  #(
    "simplifile",
    "bypasses albedo_file",
    "Use albedo_file (and albedo_file/info) for filesystem and path operations in first-party runtime code.",
  ),
  #(
    "gleam/httpc",
    "bypasses albedo_http",
    "Use albedo_sdk/http or albedo_http with network_context.connection_options() so outbound requests inherit route, TLS trust, and timeout policy.",
  ),
  #(
    "envoy",
    "bypasses albedo_env",
    "Use albedo_env (lookup, get, set, unset, all) for environment variable access.",
  ),
]

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name:,
    default_severity: rule.Warning,
    run: fn(module, source) { check(index, module, source) },
  )
}

fn check(
  index: Index,
  module: glance.Module,
  source: String,
) -> List(rule.RuleError) {
  let in_scope =
    index.paths_of(index, source)
    |> list.any(layout.is_source)
  use <- bool.guard(!in_scope, [])
  list.filter_map(module.imports, fn(definition) {
    let imported = definition.definition.module
    let location = definition.definition.location
    check_import(imported, location)
  })
}

fn check_import(
  imported: String,
  location: glance.Span,
) -> Result(rule.RuleError, Nil) {
  list.find_map(banned_modules, fn(entry) {
    let #(prefix, reason, details) = entry
    let matches =
      layout.within(imported, prefix) || layout.within(imported, prefix <> "/")
    use <- bool.guard(!matches, Error(Nil))
    Ok(rule.error(message: imported <> " " <> reason, details:, location:))
  })
}
