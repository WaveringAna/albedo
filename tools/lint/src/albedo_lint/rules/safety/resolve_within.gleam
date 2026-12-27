//// Callers outside `albedo_file` must read contained files through
//// `albedo_file.read_within` rather than calling `albedo_file.resolve_within`
//// and opening the resolved path separately.

import albedo_lint/expressions
import albedo_lint/index.{type Index}
import albedo_lint/layout
import gleam/list
import glinter/rule

const owner = "albedo_file"

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_resolve_within",
    default_severity: rule.Warning,
    run: fn(module, source) {
      let unchecked =
        index.paths_of(index, source)
        |> list.filter(layout.is_source)
        |> list.filter_map(layout.module_of)
        |> list.unique
        |> list.any(fn(path) { path != owner })
      case unchecked {
        False -> []
        True ->
          expressions.member_references(
            module,
            "albedo_file",
            "albedo_file",
            "resolve_within",
          )
          |> list.map(fn(location) {
            rule.error(
              message: "albedo_file.resolve_within checks a path before opening it",
              details: "Use albedo_file.read_within so containment is enforced at open time.",
              location:,
            )
          })
      }
    },
  )
}
