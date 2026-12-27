//// Outbound HTTP connections must read their route and trusted roots from
//// `albedo_sdk/network_context.connection_options()` rather than calling
//// `albedo_http.options()` directly outside `albedo_sdk/network_context` and
//// `albedo_http`.

import albedo_lint/expressions
import albedo_lint/index.{type Index}
import albedo_lint/layout
import gleam/list
import glinter/rule

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_http_options",
    default_severity: rule.Warning,
    run: fn(module, source) {
      let unchecked =
        index.paths_of(index, source)
        |> list.filter(layout.is_source)
        |> list.filter_map(layout.module_of)
        |> list.unique
        |> list.any(fn(path) { !is_owner(path) })
      case unchecked {
        False -> []
        True ->
          expressions.member_references(
            module,
            "albedo_http",
            "albedo_http",
            "options",
          )
          |> list.map(fn(location) {
            rule.error(
              message: "albedo_http.options bypasses the process network route and trusted roots",
              details: "Use albedo_sdk/network_context.connection_options() instead of albedo_http.options().",
              location:,
            )
          })
      }
    },
  )
}

fn is_owner(module: String) -> Bool {
  layout.within(module, "albedo_sdk/network_context")
  || layout.within(module, "albedo_http")
  || layout.within(module, "albedo_http/")
}
